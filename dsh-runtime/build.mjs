import { copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import * as esbuild from 'esbuild'

const __dirname = dirname(fileURLToPath(import.meta.url))
const DSH_REPO = process.env.DSH_REPO || '/Users/apple/deepseek-harness'

/**
 * Scan the local deepseek-harness repository and map every `@deepseek-ai/*`
 * package name (and its subpath exports) to its built ESM entrypoint.
 */
function indexDshPackages(repoRoot) {
  const pkgMap = new Map()
  const scanRoots = ['vendor', 'packages']

  function visit(dir) {
    const manifestPath = join(dir, 'package.json')
    if (existsSync(manifestPath)) {
      const pkg = JSON.parse(readFileSync(manifestPath, 'utf8'))
      if (typeof pkg.name === 'string') {
        pkgMap.set(pkg.name, { dir, pkg })
      }
      return
    }
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (!entry.isDirectory() || entry.name === 'node_modules' || entry.name.startsWith('.')) continue
      visit(join(dir, entry.name))
    }
  }

  for (const root of scanRoots) {
    const abs = join(repoRoot, root)
    if (existsSync(abs)) visit(abs)
  }
  return pkgMap
}

function resolveExportTarget(dir, target) {
  if (typeof target === 'string') return resolve(dir, target)
  if (target && typeof target === 'object') {
    for (const key of ['browser', 'import', 'default', 'module']) {
      if (target[key]) {
        const resolved = resolveExportTarget(dir, target[key])
        if (resolved) return resolved
      }
    }
  }
  return null
}

function dshResolvePlugin(pkgMap) {
  const shimsDir = join(__dirname, 'src', 'shims')
  const nodeShims = {
    'node:crypto': join(shimsDir, 'node-crypto.ts'),
    'crypto': join(shimsDir, 'node-crypto.ts'),
    'node:path': join(shimsDir, 'node-path.ts'),
    'path': join(shimsDir, 'node-path.ts'),
    'node:util/types': join(shimsDir, 'node-util-types.ts'),
    'util/types': join(shimsDir, 'node-util-types.ts'),
    'node:async_hooks': join(shimsDir, 'node-async-hooks.ts'),
    'async_hooks': join(shimsDir, 'node-async-hooks.ts'),
    'node:module': join(shimsDir, 'node-module.ts'),
    'module': join(shimsDir, 'node-module.ts'),
    'node:fs': join(shimsDir, 'node-fs.ts'),
    'fs': join(shimsDir, 'node-fs.ts'),
    'node:os': join(shimsDir, 'node-os.ts'),
    'os': join(shimsDir, 'node-os.ts'),
  }

  return {
    name: 'dsh-browser-resolve',
    setup(build) {
      build.onResolve({ filter: /^(node:)?(crypto|path|util\/types|async_hooks|module|fs|os)$/ }, (args) => {
        const target = nodeShims[args.path]
        if (target) return { path: target }
        return null
      })

      build.onResolve({ filter: /^@deepseek-ai\// }, (args) => {
        const parts = args.path.split('/')
        const pkgName = `${parts[0]}/${parts[1]}`
        const subpath = parts.length > 2 ? `./${parts.slice(2).join('/')}` : '.'
        const entry = pkgMap.get(pkgName)
        if (!entry) return null

        const { dir, pkg } = entry
        if (pkg.exports && typeof pkg.exports === 'object') {
          const exp = pkg.exports[subpath]
          if (exp) {
            const resolved = resolveExportTarget(dir, exp)
            if (resolved && existsSync(resolved)) return { path: resolved }
          }
        }
        if (subpath === '.' && pkg.main) {
          const resolved = resolve(dir, pkg.main)
          if (existsSync(resolved)) return { path: resolved }
        }
        return null
      })

      // JavaScriptCore (iOS WebKit) formats native constructors across multiple lines:
      // "function Object() {\n    [native code]\n}" whereas V8 uses single-line spacing.
      // Normalize whitespace in DSH's intrinsic constructor checks so Safari/WKWebView passes.
      build.onLoad({ filter: /deepseek-harness\/packages\/.*\/lib\/.*\.js$/ }, (args) => {
        const source = readFileSync(args.path, 'utf8')
        const target = 'Function.prototype.toString.call(constructor) === `function ${name}() { [native code] }`'
        if (!source.includes(target)) return null
        const patched = source.replaceAll(
          target,
          'Function.prototype.toString.call(constructor).replace(/\\s+/g, " ").trim() === `function ${name}() { [native code] }`',
        )
        return { contents: patched, loader: 'js' }
      })
    },
  }
}

async function main() {
  if (!existsSync(DSH_REPO)) {
    throw new Error(`DeepSeek Harness repo not found at ${DSH_REPO}. Set DSH_REPO env var.`)
  }
  const pkgMap = indexDshPackages(DSH_REPO)
  const distDir = join(__dirname, 'dist')
  mkdirSync(distDir, { recursive: true })

  // 1. Browser / iOS WKWebView IIFE bundle (exposes window.FreeMusicDSH)
  const browserResult = await esbuild.build({
    entryPoints: [join(__dirname, 'src', 'index.ts')],
    bundle: true,
    format: 'iife',
    platform: 'browser',
    target: ['safari17', 'es2022'],
    outfile: join(distDir, 'freemusic-dsh-bundle.js'),
    minify: true,
    sourcemap: true,
    nodePaths: [join(DSH_REPO, 'node_modules')],
    plugins: [dshResolvePlugin(pkgMap)],
    define: {
      'process.env.NODE_ENV': '"production"',
      'import.meta.url': '"file:///freemusic/dsh-runtime.js"',
    },
    metafile: true,
  })

  // 2. ESM bundle for Node automated testing (same browser shims, verifying exact WKWebView code)
  await esbuild.build({
    entryPoints: [join(__dirname, 'src', 'index.ts')],
    bundle: true,
    format: 'esm',
    platform: 'browser',
    target: ['es2022'],
    outfile: join(distDir, 'freemusic-dsh-runtime.mjs'),
    minify: false,
    sourcemap: true,
    nodePaths: [join(DSH_REPO, 'node_modules')],
    plugins: [dshResolvePlugin(pkgMap)],
    define: {
      'process.env.NODE_ENV': '"test"',
    },
  })

  copyFileSync(join(__dirname, 'host.html'), join(distDir, 'host.html'))

  // Sync into iOS app resources directory
  const iosResources = resolve(__dirname, '..', 'ios', 'FreeMusicApp', 'Resources')
  mkdirSync(iosResources, { recursive: true })
  copyFileSync(join(distDir, 'freemusic-dsh-bundle.js'), join(iosResources, 'freemusic-dsh-bundle.js'))
  copyFileSync(join(distDir, 'host.html'), join(iosResources, 'host.html'))

  const outputs = Object.entries(browserResult.metafile.outputs)
    .filter(([p]) => p.endsWith('.js'))
    .map(([p, info]) => `${p} (${(info.bytes / 1024).toFixed(1)} KB)`)
  console.log('Built FreeMusic DSH runtime:', outputs.join(', '))
}

main().catch((err) => {
  console.error(err)
  process.exit(1)
})
