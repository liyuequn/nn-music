export const constants = { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 }

export function accessSync(): void {
  throw new Error('node:fs accessSync is unavailable in browser runtime')
}

export function realpathSync(p: string): string {
  return p
}

export function statSync(): never {
  throw new Error('node:fs statSync is unavailable in browser runtime')
}

export default { constants, accessSync, realpathSync, statSync }
