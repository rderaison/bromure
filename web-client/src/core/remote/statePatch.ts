// Same ordered snapshot stream as the Swift clients. Only copy the path
// being edited: unchanged rows retain their identity across frames.
type Obj = Record<string, any>;
const object = (x: unknown): x is Obj => !!x && typeof x === 'object' && !Array.isArray(x);
const index = (n: unknown): n is number => Number.isSafeInteger(n) && (n as number) >= 0;
const invalid = (): never => { throw new Error('Invalid state delta'); };

export function mergeState(base: Obj, frame: Obj): Obj {
  if (!object(base) || !object(frame)) return invalid();
  if (!Object.hasOwn(frame, 'v')) {
    if (!object(frame.set) || !Array.isArray(frame.unset)) return invalid();
    const result = {...base, ...frame.set};
    for (const k of frame.unset) {
      if (typeof k !== 'string') return invalid();
      delete result[k];
    }
    return result;
  }
  if (frame.v !== 2 || !Array.isArray(frame.ops) || frame.ops.length > 256) return invalid();
  let state = {...base};
  for (const op of frame.ops) {
    if (!Array.isArray(op) || !Array.isArray(op[0]) || !op[0].length || op[0].length > 12) return invalid();
    const path = op[0];
    const edit = (value: any, depth: number): any => {
      if (depth === path.length) {
        if (op.length === 2) return op[1];
        const [, length, start, count, insert] = op;
        if (op.length !== 5 || !Array.isArray(value) || length !== value.length ||
            !index(start) || !index(count) || start > length || count > length - start ||
            !Array.isArray(insert)) return invalid();
        return value.slice(0, start).concat(insert, value.slice(start + count));
      }
      const key = path[depth];
      if (Array.isArray(value)) {
        if (!index(key) || key >= value.length) return invalid();
        const next = value.slice();
        next[key] = edit(value[key], depth + 1);
        return next;
      }
      if (!object(value) || typeof key !== 'string') return invalid();
      const exists = Object.hasOwn(value, key);
      if (depth === path.length - 1 && op.length === 1) {
        if (!exists) return invalid();
        const next = {...value};
        delete next[key];
        return next;
      }
      return {...value, [key]: edit(exists ? value[key] : undefined, depth + 1)};
    };
    state = edit(state, 0);
  }
  for (const k of ['generation','epoch']) if (Object.hasOwn(frame, k)) state[k] = frame[k];
  return state;
}
