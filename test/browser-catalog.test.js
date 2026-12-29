/**
 * BrowserCatalogService — o que cada navegador precisa e como entra no host.
 *
 * O cliente dockerode é falso: nada aqui toca o Docker real. O ponto é a
 * regra, não o daemon: Chromium/CloakBrowser baixam a BASE e constroem a
 * derivada; Firefox/Brave só puxam; gluetun só puxa; e o catálogo marca
 * "não instalado" quando o inspect devolve 404.
 */
jest.mock('dockerode', () => jest.fn().mockImplementation(() => ({ socketPath: '/var/run/docker.sock' })));

const chromiumImage = require('../src/services/chromium-image.service');
const browserImage = require('../src/services/browser-image.service');
const cloakbrowser = require('../src/services/cloakbrowser.service');

function fakeClient(present) {
  const state = {
    images: new Set(present || []),
    pulled: [],
    buildLog: [],
    modem: {
      followProgress: (stream, cb) => cb(null, [{ status: 'done' }])
    }
  };
  return {
    _state: state,
    getImage(name) {
      return {
        inspect: async () => {
          if (state.images.has(name)) {
            return { RepoDigests: [`${name}@sha256:abc`] };
          }
          throw Object.assign(new Error('No such image'), { statusCode: 404 });
        }
      };
    },
    pull: async (name) => {
      state.pulled.push(name);
      state.images.add(name);
      return {};
    },
    buildImage: async () => {
      state.buildLog.push('build');
      return {};
    }
  };
}

describe('browser-catalog', () => {
  let catalog;
  beforeEach(() => {
    jest.resetModules();
    catalog = require('../src/services/browser-catalog.service');
  });

  test('catalogo inclui gluetun + os quatro navegadores', async () => {
    const entries = await catalog.catalog({ client: fakeClient() });
    expect(entries.map((e) => e.browser)).toEqual(
      ['gluetun', 'chromium', 'cloakbrowser', 'firefox', 'brave']
    );
  });

  test('host vazio: nada instalado, bases derivadas tambem faltam', async () => {
    const entries = await catalog.catalog({ client: fakeClient() });
    for (const e of entries) {
      expect(e.installed).toBe(false);
      expect(e.digest).toBeNull();
    }
    const chromium = entries.find((e) => e.browser === 'chromium');
    expect(chromium.baseImage).toBe(chromiumImage.baseImage());
    expect(chromium.image).toBe(chromiumImage.imageFor(chromium.baseImage));
    expect(chromium.kind).toBe('derived');
    expect(chromium.baseInstalled).toBe(false);
  });

  test('imagem presente: instalada=true e digest vindo do RepoDigests', async () => {
    const firefox = catalog.BROWSERS.includes('firefox') ? 'lscr.io/linuxserver/firefox:latest' : null;
    const entries = await catalog.catalog({ client: fakeClient([firefox]) });
    const found = entries.find((e) => e.browser === 'firefox');
    expect(found.installed).toBe(true);
    expect(found.digest).toContain('sha256:abc');
    expect(found.baseInstalled).toBe(true);
  });

  test('ensureBrowser(chromium) puxa a base e constroi a derivada', async () => {
    const client = fakeClient();
    const result = await catalog.ensureBrowser('chromium', { client });
    expect(client._state.pulled).toEqual([chromiumImage.baseImage()]);
    expect(result.image).toBe(chromiumImage.imageFor(chromiumImage.baseImage()));
    expect(result.baseImage).toBe(chromiumImage.baseImage());
    expect(result.built).toBe(true);
    expect(result.already).toBe(false);
  });

  test('ensureBrowser(cloakbrowser) usa a edicao free e a base dela', async () => {
    const client = fakeClient();
    const result = await catalog.ensureBrowser('cloakbrowser', { client });
    expect(client._state.pulled).toEqual([cloakbrowser.baseImage('free')]);
    expect(result.image).toBe(cloakbrowser.image('free'));
    expect(result.built).toBe(true);
  });

  test('ensureBrowser(firefox) so puxa, sem build', async () => {
    const client = fakeClient();
    const result = await catalog.ensureBrowser('firefox', { client });
    expect(client._state.pulled).toEqual(['lscr.io/linuxserver/firefox:latest']);
    expect(result.built).toBe(false);
  });

  test('ensureBrowser rejeita navegador desconhecido', async () => {
    await expect(catalog.ensureBrowser('opera', { client: fakeClient() }))
      .rejects.toMatchObject({ status: 400 });
  });

  test('ensureGluetun so puxa a imagem do tunel', async () => {
    const client = fakeClient();
    const result = await catalog.ensureGluetun({ client });
    expect(result.browser).toBe('gluetun');
    expect(client._state.pulled).toEqual(['qmcgaw/gluetun']);
  });

  test('ensureAll cobre gluetun + chromium + cloakbrowser + firefox', async () => {
    const client = fakeClient();
    const results = await catalog.ensureAll({ client });
    expect(results.map((r) => r.browser)).toEqual(['gluetun', 'chromium', 'cloakbrowser', 'firefox']);
    expect(client._state.pulled).toContain('qmcgaw/gluetun');
    expect(client._state.pulled).toContain('lscr.io/linuxserver/chromium:latest');
    expect(client._state.pulled).toContain('cloakhq/cloakbrowser:latest');
    expect(client._state.pulled).toContain('lscr.io/linuxserver/firefox:latest');
  });
});
