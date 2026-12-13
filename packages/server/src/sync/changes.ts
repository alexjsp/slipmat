import { EventEmitter } from 'node:events'
import { eq } from 'drizzle-orm'
import type { Db, DbTx } from '../db/index.js'
import { settings } from '../db/schema.js'

const CHANGE_SEQ_KEY = 'change_seq'

/**
 * The household's change counter: a number that only goes up, moved by every
 * write a paired device needs to hear about (presets and the blocklist).
 *
 * It lives in the database, not in memory, so a cursor a device was given
 * before a restart still means the same thing after it. Writes go through
 * `write`, which takes the next value in the same transaction as the change it
 * stamps — so nothing can be read with a new number but old contents — and
 * announces it once that transaction has committed.
 */
export class ChangeCounter extends EventEmitter<{ change: [cursor: number] }> {
  constructor(private readonly db: Db) {
    super()
    // One listener per open WebSocket; a busy household passes the default ten.
    this.setMaxListeners(0)
  }

  current(): number {
    return readSeq(this.db)
  }

  /** Run `fn` in a transaction, handing it the counter's next value. */
  write<T>(fn: (tx: DbTx, seq: number) => T): T {
    let seq = 0
    const result = this.db.transaction((tx) => {
      seq = readSeq(tx) + 1
      tx.insert(settings)
        .values({ key: CHANGE_SEQ_KEY, value: String(seq) })
        .onConflictDoUpdate({ target: settings.key, set: { value: String(seq) } })
        .run()
      return fn(tx, seq)
    })
    this.emit('change', seq)
    return result
  }
}

function readSeq(db: Pick<Db, 'select'>): number {
  const row = db.select().from(settings).where(eq(settings.key, CHANGE_SEQ_KEY)).get()
  const value = Number(row?.value ?? 0)
  return Number.isSafeInteger(value) && value > 0 ? value : 0
}
