import adapter from '@sveltejs/adapter-static';
import { sveltekit } from '@sveltejs/kit/vite';
import { vitePreprocess } from '@sveltejs/vite-plugin-svelte';
import tailwindcss from '@tailwindcss/vite';
import { readFileSync, writeFileSync } from 'node:fs';
import { defineConfig, type Plugin, searchForWorkspaceRoot } from 'vite';

// `bun run dev` proxies the API to ZN (default: the mock, `bun mock/server.ts`);
// the remote page's API goes to ZINC_REMOTE when set (a running chat's /remote server)
const zn = process.env.ZN ?? 'http://127.0.0.1:9932';
const remote = process.env.ZINC_REMOTE;
const host = process.env.ZINC_HOST;
// a running chat's /remote server, when set: the remote page's API in `bun run dev`
const proxy = Object.fromEntries(
	['/zinc', '/v1', '/props', '/health'].map((p) => [
		p,
		{
			changeOrigin: true,
			// changeOrigin rewrites Host only; the server wants an Origin on its own port, so send none
			configure: (proxied) => proxied.on('proxyReq', (req) => req.removeHeader('origin')),
			target: zn
		}
	])
) as Record<string, unknown>;
if (remote) (proxy as Record<string, unknown>)['/remote'] = { target: remote };
// a running `zn host`, when set: the host page's API and its chats' proxied API
if (host) {
	(proxy as Record<string, unknown>)['/host-api'] = { target: host };
	(proxy as Record<string, unknown>)['/host/login'] = { target: host };
	(proxy as Record<string, unknown>)['/host/logout'] = { target: host };
	(proxy as Record<string, unknown>)['/s'] = { target: host };
}
// scripts/build.ts builds into builds/<time> and swaps the dist link to it
const outDir = process.env.ZINC_OUT ?? './dist';

// KaTeX's CSS lists woff2, woff and ttf; keep woff2 only
const katexWoff2: Plugin = {
	enforce: 'pre',
	name: 'zinc:katex-woff2',
	transform: (code, id) =>
		id.includes('katex') && id.endsWith('.css')
			? code.replace(/,url\([^)]*\.(woff|ttf)\) format\("(woff|truetype)"\)/g, '')
			: undefined
};

// index.html refers to "/_app/"; zn may serve the UI under a prefix
const relativeIndex: Plugin = {
	apply: 'build',
	buildApp: {
		handler() {
			const f = `${outDir}/index.html`;
			writeFileSync(f, readFileSync(f, 'utf8').replaceAll('"/_app/', '"./_app/'));
		},
		order: 'post'
	},
	name: 'zinc:relative-index'
};

export default defineConfig({
	// KaTeX's twenty fonts stay files of their own: a formula asks only for the ones it uses
	build: { assetsInlineLimit: (file, content) => !file.includes('KaTeX_') && content.length < 32000, chunkSizeWarningLimit: 3072, minify: true },
	plugins: [
		katexWoff2,
		tailwindcss(),
		sveltekit({
			adapter: adapter({ assets: outDir, fallback: 'index.html', pages: outDir, strict: true }),
			output: { bundleStrategy: 'split' },
			paths: { relative: true },
			preprocess: [vitePreprocess()],
			router: { type: 'hash' },
			serviceWorker: { register: false }
		}),
		relativeIndex
	],
	server: {
		fs: { allow: [searchForWorkspaceRoot(process.cwd())] },
		proxy
	}
});
