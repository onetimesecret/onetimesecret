// src/tests/build/jsdom-network.spec.ts

/**
 * jsdom is the DOM environment of the vitest `dom` project. Its network
 * stack (document loads, subresources, XMLHttpRequest, WebSocket) runs on
 * undici, and each jsdom major is written against one undici major's
 * handler interface. A pnpm override that forces another major installs
 * without complaint; the first sign is a request that never completes.
 *
 * Both checks read the installed packages, so an override that moves
 * undici out of the range jsdom declares fails here.
 */

import { JSDOM } from 'jsdom';
import { createServer, type Server } from 'node:http';
import { createRequire } from 'node:module';
import type { AddressInfo } from 'node:net';
import { afterAll, beforeAll, describe, expect, it } from 'vitest';

const requireFromHere = createRequire(import.meta.url);
const jsdomManifestPath = requireFromHere.resolve('jsdom/package.json');
const jsdomManifest = requireFromHere(jsdomManifestPath) as {
  dependencies: Record<string, string>;
};
// Resolved from jsdom's own directory: the copy jsdom loads, which is not
// necessarily the one a require from this file would find.
const undiciManifest = createRequire(jsdomManifestPath)('undici/package.json') as {
  version: string;
};

describe('jsdom and the undici it resolves', () => {
  it('resolves undici inside the range jsdom declares', () => {
    const declared = jsdomManifest.dependencies.undici;
    const caret = /^\^(\d+)\.(\d+)\.(\d+)$/.exec(declared);
    expect(caret, `this check reads a caret range; jsdom declares ${declared}`).not.toBeNull();

    const [major, minor, patch] = caret!.slice(1).map(Number);
    const [gotMajor, gotMinor, gotPatch] = undiciManifest.version.split('.').map(Number);
    const resolved = `jsdom declares undici ${declared} and resolves ${undiciManifest.version}`;

    expect(gotMajor, resolved).toBe(major);
    expect(gotMinor > minor || (gotMinor === minor && gotPatch >= patch), resolved).toBe(true);
  });

  describe('network I/O', () => {
    let server: Server;
    let origin: string;

    beforeAll(async () => {
      server = createServer((request, response) => {
        if (request.url === '/sub.js') {
          response.setHeader('content-type', 'text/javascript');
          response.end('document.title = "subresource ran";');
          return;
        }
        response.setHeader('content-type', 'text/html');
        response.end('<!doctype html><title>page</title><script src="/sub.js"></script>');
      });
      await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
      origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    });

    afterAll(async () => {
      server.closeAllConnections();
      await new Promise((resolve) => server.close(resolve));
    });

    // With an undici major jsdom was not written for, fromURL never settles:
    // the server answers and jsdom's handler is never told. The timeout is
    // the failure.
    it('loads a document and its script over HTTP', async () => {
      const dom = await JSDOM.fromURL(`${origin}/`, {
        resources: 'usable',
        runScripts: 'dangerously',
      });
      const { document } = dom.window;
      if (document.readyState !== 'complete') {
        await new Promise<void>((resolve) => dom.window.addEventListener('load', () => resolve()));
      }

      expect(document.title).toBe('subresource ran');
      dom.window.close();
    }, 10_000);
  });
});
