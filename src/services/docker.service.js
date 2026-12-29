/**
 * DockerService
 *
 * Ciclo de vida dos containers das instâncias: criar, iniciar, parar, remover
 * e reconciliar. A montagem da spec de cada container fica em
 * chrome-container.service.js / gluetun-container.service.js, e a descoberta
 * das instâncias em instance-discovery.service.js.
 */
const fs = require('fs');
const Docker = require('dockerode');
const tar = require('tar-stream');
const proxyInjector = require('./proxy-injector.service');
const socksRelay = require('./socks-relay.service');
const dnsRouting = require('./dns-routing.service');
const mitmProxy = require('./mitm-proxy.service');
const fingerprintService = require('./fingerprint.service');
const chromeContainer = require('./chrome-container.service');
const gluetunContainer = require('./gluetun-container.service');
const cloakbrowser = require('./cloakbrowser.service');
const browserCatalog = require('./browser-catalog.service');
const bookmarks = require('./bookmarks.service');
const profileFiles = require('./profile-files.service');

const docker = new Docker({ socketPath: '/var/run/docker.sock' });

const START_TIMEOUT = 30000;
const STOP_TIMEOUT = 15000;
// Tempo que `start()` recebe para devolver antes de conferirmos o estado.
// O `container.start()` resolve logo depois do `docker start` — ele não espera
// o processo do container: um binário que morre no arranque (ex.: `exec` de um
// caminho que não existe) só aparece no `State`/`RestartCount` do `inspect`.
const START_VERIFY_DELAY_MS = 3000;

function normalizeType(config) {
  return config.type === 'proxy' ? 'proxy' : 'vpn';
}

class DockerService {
  /**
   * Config do container do Chrome a partir da config de instância.
   * O forwarder de proxy autenticado roda no processo do dashboard, então a
   * porta dele é derivada do id da instância.
   */
  async chromeConfig(config) {
    const type = normalizeType(config);
    const browser = chromeContainer.normalizeBrowser(config.browser);
    const isCloak = cloakbrowser.isCloakBrowser(browser);
    const proxy = type === 'proxy' ? config.proxy || null : null;
    const result = {
      id: config.id,
      port: config.port,
      type,
      browser,
      fingerprint: config.fingerprint || null,
      gluetunName: `gluetun${config.id}`,
      proxy,
      // O CloakBrowser aceita usuário:senha na própria URL do proxy; o forwarder
      // só existe porque o Chrome não aceita credenciais na flag.
      forwarderPort: proxy && proxy.auth && !isCloak ? proxyInjector.getPort(config.id) : null,
      // Relay SOCKS5: só quando o proxy declara esse esquema. Existe porque a
      // credencial do SOCKS5 vai no handshake, não num cabeçalho, e o forwarder
      // HTTP não serve. É o que permite ao Firefox resolver nomes localmente.
      relayPort: proxy && proxy.auth && !isCloak && proxy.scheme === 'socks5'
        ? socksRelay.getPort(config.id) : null,
      // Resolução local de nomes no Firefox. Com SOCKS5 o Firefox resolve pelo
      // resolver do container (UseProxyForDNS: false). Com HTTP, o nome vai no
      // CONNECT; para o resolver do país ter efeito é preciso pedir ao Firefox
      // que resolva localmente (UseProxyForDNS: true na policy). Em ambos os
      // casos o resolvedor do container é que decide o DNS visto pelo whoer.
      // Firefox: resolve localmente (UseProxyForDNS). Chromium: o SOCKS5
      // normalmente resolve no proxy, mas o NOSSO relay resolve pelo pais antes
      // do CONNECT, entao tambem conta como resolucao local. Chromium+HTTP
      // continua sem (o nome vai no CONNECT e o relay nao existe).
      dnsLocal: !!proxy && (browser === 'firefox' || proxy.scheme === 'socks5'),
      // MITM: quando o perfil tem fingerprint, o tráfego HTTPS passa por um
      // proxy local que reescreve User-Agent e Sec-CH-UA* — sem isto o servidor
      // de destino vê o binário Linux mesmo com a página dizendo macOS.
      // MITM desligado por default: interceta TODO o HTTPS e apresenta uma CA
      // local que o Chrome so aceita para os 6 hosts pinados. Qualquer outro
      // site (whoer, google, banco) da ERR_CERT_AUTHORITY_INVALID. A extensao
      // ja nao consegue reescrever Sec-CH-UA* no fio, entao o MITM so trazia
      // dano. Ativar so com MITM_ENABLED=1 e com todos os hosts em MITM_HOSTS.
      mitmPort: proxy && !isCloak && config.fingerprint && process.env.MITM_ENABLED === '1'
        ? mitmProxy.getPort(config.id) : null,
      // Porta interna do navegador (9223 no CloakBrowser: o roteador que serve
      // CDP e tela) — é a que o gluetun publica no modo VPN.
      displayPort: chromeContainer.internalPortFor(browser),
      isCloak,
      // Edição do CloakBrowser (antiga sem chave / nova com licença) e a chave
      // que a instância usa — é o que o `cloakbrowser.containerEnv` transforma
      // em `CLOAKBROWSER_LICENSE_KEY` no container.
      cloakEdition: cloakbrowser.editionOf(config),
      cloakLicenseKey: isCloak ? (config.cloakLicenseKey || null) : null
    };

    // DNS do país no modo proxy. Só com resolução local (SOCKS5/Firefox) faz
    // sentido: com proxy HTTP o nome vai no CONNECT e o resolvedor local nunca
    // é consultado. O país vem do fingerprint da instância, que já é alinhado
    // ao IP de saída. Preparar aqui guarda o IP em cache para que as chamadas
    // síncronas (buildHostConfig/matchesSpec) sejam determinísticas.
    if (type === 'proxy' && result.dnsLocal && !isCloak) {
      const fp = config.fingerprint || {};
      // O país pode vir em vários sítios. Na instância 6 (criada à mão) o
      // código está em `fingerprint.geo.countryCode`, não em `fingerprint.country`.
      const country = fp.countryCode || fp.country
        || (fp.geo && (fp.geo.countryCode || fp.geo.country))
        || config.proxyCountry || null;
      if (country) {
        await dnsRouting.prepare(country);
        result.dnsResolver = dnsRouting.configFor(country).resolver;
      }
    }

    return result;
  }

  /**
   * Garante que o container do Chrome existe com a spec do perfil atual
   * (TZ/idioma/imagem/rede), recriando quando necessário. Recriar apaga o
   * /config do perfil — re-injete o fingerprint depois.
   */
  async ensureChromeContainer(config) {
    return chromeContainer.ensure(await this.chromeConfig(config));
  }

  /**
   * Recria apenas o container do navegador, mantendo o túnel de pé (o IP de
   * saída não muda). Usado quando o perfil passou a apontar outro fuso/idioma
   * e ainda não há sessão do usuário para preservar.
   */
  async recreateChromeContainer(config) {
    await chromeContainer.remove(config.id);
    return chromeContainer.ensure(await this.chromeConfig(config));
  }

  /**
   * Garante a imagem do navegador antes de criar o container.
   *
   * A regra de "como a imagem entra no host" mora no browser-catalog.service
   * (a BASE vem de registry; a derivada é construída localmente — baixar pelo
   * nome derivado falharia sempre). Aqui só entra a edição do CloakBrowser:
   * só a Pro baixa o binário com a chave, por instância.
   */
  async ensureBrowserImage(browser, edition) {
    if (cloakbrowser.isCloakBrowser(browser)) {
      if (cloakbrowser.editionOf(edition) === 'pro') {
        const base = cloakbrowser.baseImage('pro');
        await this._pullImage(base);
        const browserImage = require('./browser-image.service');
        return browserImage.ensureImage(base);
      }
      const result = await browserCatalog.ensureBrowser('cloakbrowser');
      return result.image;
    }
    if (browser === 'chromium' || browser === undefined || browser === null) {
      const result = await browserCatalog.ensureBrowser('chromium');
      return result.image;
    }
    return browserCatalog.ensureBrowser(browser).then((r) => r.image);
  }

  /**
   * Corre o `cloakbrowser update` num container descartável, com o cache de
   * binários montado: baixa a versão mais recente do vendor, quando existir.
   *
   * O container é à parte de propósito — nenhuma instância é tocada. O binário
   * novo fica no volume partilhado (`cloakbrowser-bin`) e passa a ser usado
   * quando a instância for recriada.
   *
   * `client` é injetável nos testes (mesmo padrão de `listPublishedPorts`).
   *
   * @returns {Promise<{status:number, output:string}>}
   */
  async updateCloakBinary({ image, licenseKey, client = docker }) {
    const container = await client.createContainer({
      Image: image,
      Cmd: ['/bin/sh', '-lc', cloakbrowser.updateCommand()],
      Env: [
        `CLOAKBROWSER_LICENSE_KEY=${licenseKey}`,
        `CLOAKBROWSER_CACHE_DIR=${cloakbrowser.CACHE_DIR}`
      ],
      // Com tty a saída chega como texto simples, sem os cabeçalhos de
      // multiplexação que o Docker acrescenta quando não há tty.
      Tty: true,
      HostConfig: { Binds: [cloakbrowser.cacheBind()] }
    });

    try {
      await container.start();
      const result = await container.wait();
      const logs = await container.logs({ stdout: true, stderr: true });
      return { status: result.StatusCode, output: String(logs) };
    } finally {
      await container.remove({ force: true }).catch(() => {});
    }
  }

  /**
   * Lê um ficheiro de dentro do container. Funciona com o container parado
   * (`getArchive` lê o sistema de ficheiros; não precisa do processo a correr).
   *
   * @returns {Promise<string|null>} conteúdo em UTF-8, ou null se não existir
   */
  async readContainerFile(id, filePath, client = docker) {
    let stream;
    try {
      stream = await client.getContainer(`chrome${id}`).getArchive({ path: filePath });
    } catch (err) {
      if (err.statusCode === 404) return null;
      throw err;
    }

    const chunks = [];
    await new Promise((resolve, reject) => {
      const extract = tar.extract();
      extract.on('entry', (header, entry, next) => {
        const parts = [];
        entry.on('data', (chunk) => parts.push(chunk));
        entry.on('end', () => {
          chunks.push(Buffer.concat(parts));
          next();
        });
      });
      extract.on('error', reject);
      extract.on('finish', resolve);
      stream.on('error', reject);
      stream.pipe(extract);
    });

    return chunks.length ? Buffer.concat(chunks).toString('utf-8') : null;
  }

  /**
   * Escreve um ficheiro dentro do container, criando as pastas que faltarem.
   *
   * O `putArchive` extrai a partir de uma pasta que existe sempre (`root`) e o
   * tar leva as entradas de diretório — é assim que a pasta do perfil nasce com
   * o dono certo. Sem isso o `putArchive` falharia (não cria a pasta de destino)
   * e um ficheiro de root ficaria só de leitura para o navegador da LinuxServer,
   * que corre como `PUID`/`PGID`.
   *
   * Funciona com o container parado.
   *
   * @param {object} options { root, relativePath, content, filePath, bytes, uid, gid }
   */
  async writeContainerFile(id, { root, relativePath, content, filePath, bytes, uid = 0, gid = 0 }, client = docker) {
    const parts = String(relativePath).split('/').filter(Boolean);
    // Três origens possíveis: texto (política, marcadores), binário em memória
    // (ficheiro pequeno) e um ficheiro JÁ no disco (envio grande). No terceiro
    // caso o conteúdo nunca passa pela memória do dashboard: o tar lê o disco em
    // blocos e o docker escreve no container.
    const buffer = filePath ? null : (Buffer.isBuffer(content) ? content : Buffer.from(String(content), 'utf-8'));
    const size = filePath ? Number(bytes || 0) : buffer.length;

    const pack = tar.pack();
    for (let i = 1; i < parts.length; i++) {
      pack.entry({ name: parts.slice(0, i).join('/'), type: 'directory', mode: 0o755, uid, gid });
    }

    const header = { name: parts.join('/'), size, mode: 0o644, uid, gid };
    if (filePath) {
      // O `pack.entry(header, stream)` NÃO escreve o conteúdo: a entrada fica com
      // 0 bytes e o envio nunca termina (verificado no servidor, com um ficheiro
      // de 5 MB a sair com 0 bytes). O que funciona é abrir a entrada vazia e
      // escrever nela — e com o envio JÁ a correr, para o ficheiro fluir do disco
      // para o docker sem ficar todo em memória.
      const envio = client.getContainer(`chrome${id}`).putArchive(pack, { path: root });

      await new Promise((resolve, reject) => {
        const origem = fs.createReadStream(filePath);
        const entrada = pack.entry(header);
        origem.on('error', reject);
        entrada.on('error', reject);
        entrada.on('finish', resolve);
        origem.pipe(entrada);
      });

      pack.finalize();
      await envio;
      return `${root}/${parts.join('/')}`;
    }

    pack.entry(header, buffer);
    pack.finalize();

    await client.getContainer(`chrome${id}`).putArchive(pack, { path: root });
    return `${root}/${parts.join('/')}`;
  }

  /**
   * Garante os marcadores de trabalho no perfil do navegador.
   *
   * Corre ANTES de o navegador arrancar (é ele quem reescreve o arquivo ao
   * fechar) e nunca apaga marcadores do usuário: só acrescenta o que falta.
   *
   * @returns {Promise<{path: string, added: number, skipped: boolean}>}
   */
  async seedBookmarks(id, browser, client = docker) {
    const target = chromeContainer.normalizeBrowser(browser);
    const file = bookmarks.fileFor(target);

    const current = await this.readContainerFile(id, file, client);
    const result = bookmarks.build(current);
    if (result.skipped) {
      console.warn(`[WARN] [docker-service] Bookmarks de chrome${id} ilegível: não foi tocado`);
      return { path: file, added: 0, skipped: true };
    }

    // Sem nada novo e com o arquivo já lá, não vale a pena mexer.
    if (!current || result.added > 0) {
      await this.writeContainerFile(id, {
        root: bookmarks.rootFor(target),
        relativePath: bookmarks.relativeFileFor(target),
        content: `${JSON.stringify(result.bookmarks, null, 3)}\n`,
        ...bookmarks.ownerFor(target)
      }, client);
    }

    return { path: file, added: result.added, skipped: false };
  }

  /**
   * Grava um ficheiro enviado pelo usuário na pasta de Downloads do perfil.
   *
   * É assim que uma foto/vídeo chega ao container para ser publicado nas redes:
   * o seletor de ficheiros do site abre o sistema de ficheiros do CONTAINER, e
   * não o computador de quem usa o dashboard.
   *
   * O ficheiro chega como Buffer (pedido pequeno, em base64) ou como
   * `{path, bytes}` — o caminho de um ficheiro já no disco, que é o que o envio
   * grande usa para não passar pela memória.
   *
   * @returns {Promise<{path: string, name: string, bytes: number}>}
   */
  async saveProfileFile(id, browser, name, source, client = docker) {
    const target = profileFiles.targetFor(browser, name);
    const fromDisk = !!source && typeof source === 'object' && !Buffer.isBuffer(source) && !!source.path;
    const bytes = fromDisk ? Number(source.bytes || 0) : source.length;

    await this.writeContainerFile(id, {
      root: target.root,
      relativePath: target.relativePath,
      content: fromDisk ? null : source,
      filePath: fromDisk ? source.path : null,
      bytes,
      uid: target.uid,
      gid: target.gid
    }, client);

    return { path: target.path, name: target.relativePath.split('/').pop(), bytes };
  }

  /** Sobe o container do túnel (se existir e estiver parado). */
  async startVpnContainer(id) {
    if (!(await gluetunContainer.exists(id))) return false;
    const started = await gluetunContainer.start(id);
    if (started) await this._sleep(2000);
    return started;
  }

  /**
   * Portas publicadas por QUALQUER container do host (inclusive de outros
   * apps). O dashboard só conhece as portas das próprias instâncias, então sem
   * esta lista ele pode escolher uma porta já ocupada e o Docker falha ao subir
   * o container ("address already in use").
   *
   * @param {object} [client] cliente dockerode (injetável nos testes)
   * @returns {Promise<Set<number>>}
   */
  async listPublishedPorts(client = docker) {
    try {
      const containers = await client.listContainers({ all: true });
      const ports = new Set();
      for (const container of containers) {
        for (const mapping of container.Ports || []) {
          if (mapping.PublicPort) ports.add(mapping.PublicPort);
        }
      }
      return ports;
    } catch (err) {
      // Sem Docker não há como saber; quem chama decide o que fazer.
      return new Set();
    }
  }

  /** O container do Chrome já está rodando? */
  async isChromeRunning(id) {
    try {
      const info = await docker.getContainer(`chrome${id}`).inspect();
      return !!(info.State && info.State.Running);
    } catch (err) {
      return false;
    }
  }

  /** País pedido ao túnel (SERVER_COUNTRIES do container do gluetun). */
  async getVpnCountry(id) {
    const info = await gluetunContainer.inspect(id);
    if (!info) return null;
    const entry = (info.Config.Env || []).find((item) => item.startsWith('SERVER_COUNTRIES='));
    return entry ? entry.slice('SERVER_COUNTRIES='.length) : null;
  }

  async startInstance(id) {
    await this.startVpnContainer(id);

    const chrome = docker.getContainer(`chrome${id}`);
    let chromeInfo;
    try {
      chromeInfo = await chrome.inspect();
    } catch (err) {
      if (err.statusCode === 404) {
        throw new Error(
          `chrome${id} não existe. Crie a instância primeiro (a criação garante a imagem e o container).`
        );
      }
      throw err;
    }
    if (chromeInfo.State.Running) return;
    await this._startWithTimeout(chrome, START_TIMEOUT);
    // `container.start()` só diz que o Docker aceitou a ordem — um processo
    // que morre no arranque (binário ausente, etc.) ainda devolve sucesso
    // aqui. Confere o `State` depois de um intervalo: se o container já
    // saiu, a falha é real e tem de subir, não virar "iniciado" na tela.
    await this._sleep(START_VERIFY_DELAY_MS);
    const after = await chrome.inspect();
    if (after.State.Running) return;
    const err = new Error(
      `chrome${id} não ficou em execução (state=${after.State.Status}` +
        (typeof after.State.ExitCode === 'number' ? `, exit=${after.State.ExitCode}` : '') +
        (after.RestartCount ? `, restarts=${after.RestartCount}` : '') + `). ` +
        `Verifique com "docker logs chrome${id}".`
    );
    err.containerState = after.State;
    err.restartCount = after.RestartCount;
    throw err;
  }

  async stopInstance(id) {
    try {
      const chrome = docker.getContainer(`chrome${id}`);
      const chromeInfo = await chrome.inspect();
      if (chromeInfo.State.Running) {
        await this._stopWithTimeout(chrome, STOP_TIMEOUT);
      }
    } catch (err) {
      if (err.statusCode !== 404) {
        console.warn(`[WARN] Erro ao parar chrome${id}:`, err.message);
      }
    }

    try {
      await gluetunContainer.stop(id);
    } catch (err) {
      console.warn(`[WARN] Erro ao parar gluetun${id}:`, err.message);
    }
  }

  /**
   * Cria uma instância. config.type = 'vpn' (gluetun + chrome) ou 'proxy'
   * (só chrome). Para proxy: config.proxy = { host, port, user, pass, scheme, auth }.
   */
  async createInstance(config) {
    config.browser = chromeContainer.normalizeBrowser(config.browser);
    await this.ensureBrowserImage(config.browser, config.cloakEdition);

    if (normalizeType(config) === 'proxy') {
      return this._createProxyInstance(config);
    }
    return this._createVpnInstance(config);
  }

  async _createVpnInstance(config) {
    const id = config.id;
    const domain = process.env.DOMAIN || 'sakr.ath.cx';
    const vpnProvider = config.vpnProvider === 'expressvpn' ? 'expressvpn' : 'surfshark';
    const credentials = require('./vpn-credentials.service').getEffective(vpnProvider);
    const openvpnUser = config.openvpnUser || credentials.user;
    const openvpnPassword = config.openvpnPassword || credentials.pass;

    if (!openvpnUser || !openvpnPassword) {
      throw Object.assign(
        new Error(`Credenciais do ${vpnProvider} não configuradas. Salve-as em "Credenciais VPN"`),
        { status: 400 }
      );
    }

    await this._pullImage(gluetunContainer.GLUETUN_IMAGE);

    const gluetun = await gluetunContainer.create({
      id,
      port: config.port,
      vpnProvider,
      openvpnUser,
      openvpnPassword,
      serverCountries: config.serverCountries || 'United States',
      displayPort: chromeContainer.internalPortFor(config.browser)
    });

    try {
      await chromeContainer.create(await this.chromeConfig(config));

      // Injeta a extensão de fingerprint (putArchive funciona com o container
      // parado) ANTES de qualquer start — a extensão fica persistida no perfil.
      // O CloakBrowser não usa extensão: o stealth dele é compilado no binário.
      if (!cloakbrowser.isCloakBrowser(config.browser)) {
        await this._injectFingerprint(id, config.fingerprint);
      }

      return {
        id,
        type: 'vpn',
        vpnProvider,
        browser: config.browser,
        gluetunContainer: `gluetun${id}`,
        chromeContainer: `chrome${id}`,
        port: config.port,
        subdomain: `chrome${id}.${domain}`,
        status: 'stopped',
        createdAt: new Date().toISOString()
      };
    } catch (err) {
      try {
        await gluetun.remove({ force: true });
      } catch (removeErr) {
        console.error('[ERROR] Rollback falhou ao remover gluetun:', removeErr.message);
      }
      throw err;
    }
  }

  async _createProxyInstance(config) {
    const id = config.id;
    const domain = process.env.DOMAIN || 'sakr.ath.cx';
    const proxy = config.proxy || {};
    const auth = !!(proxy.auth && proxy.user && proxy.pass);
    config.proxy = Object.assign({}, proxy, { auth });

    const isCloak = cloakbrowser.isCloakBrowser(config.browser);
    await chromeContainer.create(await this.chromeConfig(config));

    // O CloakBrowser traz a impressão digital no binário: nada de extensão.
    if (!isCloak) await this._injectFingerprint(id, config.fingerprint);

    // No modo autenticado, sobe o forwarder local agora (antes do start) para
    // que o Chrome já encontre o injetor ativo ao iniciar. O CloakBrowser não
    // precisa dele: as credenciais vão na própria URL do proxy.
    // MITM: sobe antes do forwarder porque, quando existe, é ELE que o Chrome
    // usa como proxy — o forwarder simples vira só o caminho de saída dele.
    // Sem fingerprint não há o que reescrever, e o MITM não sobe.
    if (!isCloak && config.fingerprint) {
      try {
        await mitmProxy.start(id, auth ? {
          host: proxy.host,
          port: proxy.port,
          user: proxy.user,
          pass: proxy.pass,
          scheme: proxy.scheme || 'http'
        } : null, config.fingerprint);
        console.log(`[INFO] [mitm] Cabeçalhos de identidade reescritos para chrome${id}`);
      } catch (err) {
        // Falhar aqui não pode impedir a instância de subir: sem MITM o perfil
        // continua funcionando, só com os cabeçalhos do binário.
        console.error(`[ERROR] [mitm] Falha ao iniciar MITM de chrome${id}:`, err.message);
      }
    }

    if (auth && !isCloak) {
      try {
        await proxyInjector.start(id, {
          host: proxy.host,
          port: proxy.port,
          user: proxy.user,
          pass: proxy.pass,
          scheme: proxy.scheme || 'http'
        });
        console.log(`[INFO] [proxy] Forwarder de autenticação ativo para chrome${id}`);
      } catch (err) {
        console.error(`[ERROR] [proxy] Falha ao iniciar forwarder de chrome${id}:`, err.message);
        await chromeContainer.remove(id).catch(() => { /* ignore */ });
        throw Object.assign(new Error('Falha ao preparar proxy autenticado'), { status: 500 });
      }
    }

    // Relay SOCKS5: so quando o proxy declara esse esquema. E um caminho
    // alternativo ao forwarder HTTP, nao encadeado: o Firefox usa um ou outro
    // conforme a politica. Existe porque a credencial do SOCKS5 vai no
    // handshake, e o forwarder HTTP (que injeta cabecalho) nao serve.
    if (auth && !isCloak && proxy.scheme === 'socks5') {
      try {
        await socksRelay.start(id, {
          host: proxy.host,
          port: proxy.port,
          user: proxy.user,
          pass: proxy.pass,
          // O relay resolve o nome pelo resolvedor do pais antes de mandar o
          // CONNECT ao proxy. Sem isto o Chromium entrega o nome ao proxy e o
          // whoer ve o DNS do proxy (Canada), mesmo com IP brasileiro.
          dnsServer: config.dnsResolver && config.dnsResolver.ip ? config.dnsResolver.ip : null
        });
        console.log(`[INFO] [socks-relay] Relay SOCKS5 ativo para chrome${id}`);
      } catch (err) {
        console.error(`[ERROR] [socks-relay] Falha ao iniciar relay de chrome${id}:`, err.message);
        await chromeContainer.remove(id).catch(() => { /* ignore */ });
        throw Object.assign(new Error('Falha ao preparar proxy SOCKS5 autenticado'), { status: 500 });
      }
    }

    return {
      id,
      type: 'proxy',
      browser: config.browser,
      auth,
      gluetunContainer: null,
      chromeContainer: `chrome${id}`,
      port: config.port,
      subdomain: `chrome${id}.${domain}`,
      status: 'stopped',
      createdAt: new Date().toISOString()
    };
  }

  /**
   * Remove os CONTAINERS de uma instância preservando o volume do perfil.
   *
   * É o que a troca de país/proxy precisa: os containers são refeitos do zero
   * (comando, ambiente, rede), mas a sessão do usuário — cookies, login — fica.
   * `removeInstance` apaga o volume e serve só para REMOVER a instância.
   */
  async removeContainers(id) {
    try {
      await chromeContainer.remove(id);
    } catch (err) {
      console.warn(`[WARN] Erro ao remover chrome${id}:`, err.message);
    }

    try {
      await gluetunContainer.remove(id);
    } catch (err) {
      console.warn(`[WARN] Erro ao remover gluetun${id}:`, err.message);
    }
  }

  async removeInstance(id) {
    await this.removeContainers(id);

    // O perfil (cookies/login) morre junto com a instância.
    try {
      await chromeContainer.removeProfileVolume(id);
    } catch (err) {
      console.warn(`[WARN] Erro ao remover o volume do perfil ${id}:`, err.message);
    }
  }

  async getContainerHealth(name) {
    try {
      const info = await docker.getContainer(name).inspect();
      if (!info.State.Running) return 'stopped';
      if (info.State.Health) {
        return info.State.Health.Status === 'healthy' ? 'running' : 'unhealthy';
      }
      return 'running';
    } catch (err) {
      return 'unknown';
    }
  }

  /** Injeta a extensão de fingerprint, sem derrubar a criação se falhar. */
  async _injectFingerprint(id, fingerprint) {
    if (!fingerprint) return;
    try {
      await fingerprintService.inject(`chrome${id}`, fingerprint);
      console.log(`[INFO] [fingerprint] Extensao injetada em chrome${id} (seed=${fingerprint.seed})`);
    } catch (err) {
      console.warn(`[WARN] [fingerprint] Falha ao injetar em chrome${id}:`, err.message);
    }
  }

  async _pullImage(imageName) {
    try {
      await docker.getImage(imageName).inspect();
    } catch (err) {
      if (err.statusCode === 404) {
        console.log(`[INFO] Baixando imagem ${imageName}...`);
        const stream = await docker.pull(imageName);
        await new Promise((resolve, reject) => {
          docker.modem.followProgress(stream, (pullErr, output) => {
            if (pullErr) reject(pullErr);
            else resolve(output);
          });
        });
        console.log(`[INFO] Imagem ${imageName} baixada com sucesso`);
      } else {
        throw err;
      }
    }
  }

  async _startWithTimeout(container, timeout) {
    return Promise.race([
      container.start(),
      new Promise((_, reject) =>
        setTimeout(() => reject(new Error('Timeout ao iniciar container')), timeout)
      )
    ]);
  }

  async _stopWithTimeout(container, timeout) {
    try {
      await Promise.race([
        container.stop({ t: Math.floor(timeout / 1000) }),
        new Promise((_, reject) =>
          setTimeout(() => reject(new Error('Timeout ao parar container')), timeout)
        )
      ]);
    } catch (err) {
      if (err.message.includes('Timeout')) {
        try {
          await container.kill();
        } catch (killErr) {
          // Ignore
        }
      } else if (err.statusCode !== 304) {
        throw err;
      }
    }
  }

  _sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }
}

module.exports = new DockerService();
