/**
 * BrowserCatalogService
 *
 * Catálogo dos navegadores e das imagens que cada um precisa no host, e o
 * único lugar que decide COMO uma imagem entra no host.
 *
 * Por que isto existe separado de `docker.service.ensureBrowserImage`: aquele
 * método é chamado ao criar uma instância — mas o instalador e a página de
 * administração precisam dizer a MESMA coisa sobre o que está instalado, e
 * sem repetir a lógica de "Chromium é derivado, Brave é pull, CloakBrowser
 * não usa pull". Antes, quem queria preparar o host tinha de saber de
 * cor: `docker pull lscr.io/linuxserver/chromium:latest` e construir a
 * derivada, e o CloakBrowser não se instala assim nenhum.
 *
 * A regra de ouro, herdada dos serviços de imagem: só a BASE vem de
 * registry. As derivadas (Chromium sem `--test-type`, CloakBrowser com
 * KasmVNC) são construídas localmente, a partir da base já baixada. Baixar
 * pelo nome derivado falharia sempre — ela não está em registry nenhum.
 *
 * O CloakBrowser instala só a edição FREE (binário na imagem, sem chave).
 * A edição Pro baixa o binário do vendor com licença, por instância, e não
 * é algo que um instalador deva fazer sem chave — o botão Pro da página
 * continua sendo o caminho.
 */
const Docker = require('dockerode');
const dockerode = new Docker({ socketPath: '/var/run/docker.sock' });

const chromeContainer = require('./chrome-container.service');
const chromiumImage = require('./chromium-image.service');
const browserImage = require('./browser-image.service');
const cloakbrowser = require('./cloakbrowser.service');
const gluetunContainer = require('./gluetun-container.service');

// Browsers que a UI oferece, na ordem em que aparecem no formulário de
// criação. 'brave' saiu das opções, mas segue no catálogo para hosts com
// instância antiga: instalar a imagem é o que a faz voltar a subir.
const BROWSERS = ['chromium', 'cloakbrowser', 'firefox', 'brave'];

const DESCRIPTIONS = {
  chromium: 'Chromium (LinuxServer, sem --test-type)',
  cloakbrowser: 'CloakBrowser antidetect (KasmVNC no lugar do Xvfb)',
  firefox: 'Firefox (LinuxServer)',
  brave: 'Brave (LinuxServer, legado)'
};

/** Tag de uma referência (":latest" → "latest"); sem tag, "latest". */
function tagOf(reference) {
  const match = String(reference || '').match(/:([^/:]+)$/);
  return match ? match[1] : 'latest';
}

/** Estado instalado de uma imagem: { installed, digest } — sem lançar. */
async function inspectImage(client, image) {
  try {
    const info = await client.getImage(image).inspect();
    const digests = info.RepoDigests || [];
    return {
      installed: true,
      digest: digests.length ? String(digests[0]) : null
    };
  } catch (err) {
    if (err.statusCode === 404) return { installed: false, digest: null };
    return { installed: false, digest: null, error: err.message || 'falha ao inspecionar' };
  }
}

/**
 * Catálogo com o que cada navegador usa e o que já está no host. Inclui o
 * gluetun (túnel das instâncias VPN), que não é navegador, mas sem ele a
 * primeira instância VPN não sobe — por isso ele também entra no "instalar
 * tudo".
 *
 * @param {object} [options] client dockerode injetável (para testes)
 * @returns {Promise<Array<{browser, description, baseImage, image, kind,
 *   installed, baseInstalled, digest, error}>>}
 */
async function catalog(options = {}) {
  const client = options.client || dockerode;
  const results = [];

  results.push({
    browser: 'gluetun',
    description: 'Gluetun (túnel VPN)',
    baseImage: gluetunContainer.GLUETUN_IMAGE,
    image: gluetunContainer.GLUETUN_IMAGE,
    kind: 'official',
    ...(await inspectImage(client, gluetunContainer.GLUETUN_IMAGE).then((s) => ({
      installed: s.installed,
      digest: s.digest,
      baseInstalled: true,
      error: s.error || null
    })).catch((err) => ({ installed: false, digest: null, baseInstalled: true, error: err.message || null })))
  });

  for (const browser of BROWSERS) {
    let entry;
    if (browser === 'chromium') {
      const base = chromiumImage.baseImage();
      const image = chromiumImage.imageFor(base);
      entry = { browser, description: DESCRIPTIONS.chromium, baseImage: base, image, kind: 'derived' };
    } else if (cloakbrowser.isCloakBrowser(browser)) {
      const base = cloakbrowser.baseImage('free');
      const image = cloakbrowser.image('free');
      entry = { browser, description: DESCRIPTIONS.cloakbrowser, baseImage: base, image, kind: 'derived' };
    } else {
      const image = chromeContainer.imageFor(browser);
      entry = { browser, description: DESCRIPTIONS[browser] || browser, baseImage: image, image, kind: 'official' };
    }

    try {
      const [local, base] = await Promise.all([
        inspectImage(client, entry.image),
        entry.kind === 'derived' ? inspectImage(client, entry.baseImage) : Promise.resolve(null)
      ]);
      entry.installed = local.installed;
      entry.digest = local.digest;
      entry.baseInstalled = entry.kind === 'derived' ? Boolean(base && base.installed) : true;
      entry.error = local.error || (base && base.error) || null;
    } catch (err) {
      entry.installed = false;
      entry.baseInstalled = false;
      entry.digest = null;
      entry.error = err.message || 'falha ao inspecionar';
    }
    results.push(entry);
  }

  return results;
}

/** Puxa uma imagem do registry, sempre (não só quando falta). */
async function pull(client, image) {
  const stream = await client.pull(image);
  await new Promise((resolve, reject) => {
    // Pull (ao contrário do build) entrega o erro no callback — mas o
    // errorDetail também pode chegar numa linha antes do fim; trata os dois
    // caminhos para nunca declarar uma imagem baixada que não existe.
    client.modem.followProgress(
      stream,
      (err, output) => {
        if (err) return reject(err);
        const failure = Array.isArray(output)
          ? output.find((line) => line && (line.errorDetail || line.error))
          : null;
        if (failure) {
          const detail = failure.errorDetail || {};
          return reject(
            new Error(`pull de ${image} falhou: ${detail.message || failure.error || 'erro desconhecido'}`)
          );
        }
        resolve();
      },
      (line) => {
        if (line && line.errorDetail) {
          reject(new Error(`pull de ${image} falhou: ${line.errorDetail.message || 'erro desconhecido'}`));
        }
      }
    );
  });
}

/**
 * Garante o navegador no host: baixa a base e, quando a imagem é derivada,
 * constrói a derivada em cima dela.
 *
 * @param {string} browser chromium | cloakbrowser | firefox | brave
 * @param {object} [options] client dockerode injetável (para testes)
 * @returns {Promise<{browser, image, baseImage, installed, built, already}>}
 */
async function ensureBrowser(browser, options = {}) {
  const client = options.client || dockerode;
  if (!BROWSERS.includes(browser)) {
    throw Object.assign(new Error(`Navegador inválido. Use um de: ${BROWSERS.join(', ')}`), { status: 400 });
  }

  if (browser === 'chromium') {
    const base = chromiumImage.baseImage();
    const before = await inspectImage(client, chromiumImage.imageFor(base));
    await pull(client, base);
    await chromiumImage.ensureImage(base);
    return { browser, image: chromiumImage.imageFor(base), baseImage: base, installed: true, built: true, already: before.installed };
  }

  if (cloakbrowser.isCloakBrowser(browser)) {
    // Só a edição free: sem chave, o Pro nem tem o que baixar.
    const base = cloakbrowser.baseImage('free');
    const before = await inspectImage(client, cloakbrowser.image('free'));
    await pull(client, base);
    await browserImage.ensureImage(base);
    return { browser, image: cloakbrowser.image('free'), baseImage: base, installed: true, built: true, already: before.installed };
  }

  const image = chromeContainer.imageFor(browser);
  const before = await inspectImage(client, image);
  await pull(client, image);
  return { browser, image, baseImage: image, installed: true, built: false, already: before.installed };
}

/**
 * Garante o túnel (gluetun), que toda instância VPN usa e que não é um
 * navegador — mas sem ele a primeira instância VPN falha na criação.
 */
async function ensureGluetun(options = {}) {
  const client = options.client || dockerode;
  const image = gluetunContainer.GLUETUN_IMAGE;
  const before = await inspectImage(client, image);
  await pull(client, image);
  return { browser: 'gluetun', image, baseImage: image, installed: true, built: false, already: before.installed };
}

/** Tudo que uma instalação nova precisa: gluetun + navegadores oferecidos. */
async function ensureAll(options = {}) {
  const results = [];
  for (const browser of ['gluetun', 'chromium', 'cloakbrowser', 'firefox']) {
    results.push(browser === 'gluetun' ? await ensureGluetun(options) : await ensureBrowser(browser, options));
  }
  return results;
}

module.exports = {
  BROWSERS,
  GLUETUN_IMAGE: gluetunContainer.GLUETUN_IMAGE,
  catalog,
  ensureBrowser,
  ensureGluetun,
  ensureAll,
  inspectImage,
  pull,
  tagOf
};
