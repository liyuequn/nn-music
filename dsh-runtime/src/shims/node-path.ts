export const sep = '/'

export function isAbsolute(p: string): boolean {
  return typeof p === 'string' && p.startsWith('/')
}

export function normalize(p: string): string {
  if (!p) return '.'
  const absolute = p.startsWith('/')
  const parts = p.split('/').filter(Boolean)
  const stack: string[] = []
  for (const part of parts) {
    if (part === '.') continue
    if (part === '..') {
      if (stack.length > 0 && stack[stack.length - 1] !== '..') stack.pop()
      else if (!absolute) stack.push('..')
    } else {
      stack.push(part)
    }
  }
  const joined = stack.join('/')
  return absolute ? `/${joined}` : joined || '.'
}

export function join(...segments: string[]): string {
  return normalize(segments.filter(Boolean).join('/'))
}

export function resolve(...segments: string[]): string {
  let out = ''
  for (let i = segments.length - 1; i >= 0; i -= 1) {
    const seg = segments[i]
    if (!seg) continue
    out = out ? `${seg}/${out}` : seg
    if (seg.startsWith('/')) break
  }
  return normalize(out.startsWith('/') ? out : `/${out}`)
}

export function dirname(p: string): string {
  if (!p) return '.'
  const clean = p.endsWith('/') && p.length > 1 ? p.slice(0, -1) : p
  const idx = clean.lastIndexOf('/')
  if (idx === -1) return '.'
  if (idx === 0) return '/'
  return clean.slice(0, idx)
}

export function basename(p: string): string {
  const clean = p.endsWith('/') && p.length > 1 ? p.slice(0, -1) : p
  const idx = clean.lastIndexOf('/')
  return idx === -1 ? clean : clean.slice(idx + 1)
}

export const posix = { sep, isAbsolute, normalize, join, resolve, dirname, basename }
export default posix
