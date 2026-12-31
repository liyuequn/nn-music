export function createRequire(_url: string | URL) {
  return function requireShim(id: string): unknown {
    if (id.endsWith('package.json')) {
      return { name: '@deepseek-ai/dsh-llm', version: '0.1.7-rc.1' }
    }
    throw new Error(`Browser shim createRequire does not support dynamic require("${id}")`)
  }
}

export default { createRequire }
