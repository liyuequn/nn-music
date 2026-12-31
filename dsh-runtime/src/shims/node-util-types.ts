export function isPromise(value: unknown): value is Promise<unknown> {
  return value instanceof Promise
    || (value !== null && (typeof value === 'object' || typeof value === 'function')
      && typeof (value as { then?: unknown }).then === 'function')
}

export function isNativeError(value: unknown): value is Error {
  return value instanceof Error
}

export default { isPromise, isNativeError }
