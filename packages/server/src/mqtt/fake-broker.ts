import type { MqttClientLike, MqttConnect, MqttConnectOptions } from './client.js'

/**
 * An in-memory MQTT broker, enough for the publisher's tests: retained
 * messages, wildcard subscriptions, wills, and a broker that can go down.
 *
 * Delivery is deferred to the next turn of the event loop, as it would be over
 * a socket, so a test settles with `await broker.settle()`.
 */
export class FakeMqttBroker {
  readonly retained = new Map<string, string>()
  /** Every publish that reached the broker, in order. */
  readonly log: { topic: string; payload: string; retain: boolean; clientId: string }[] = []
  readonly clients: FakeMqttClient[] = []
  private up = true

  connect: MqttConnect = async (options) => {
    const client = new FakeMqttClient(this, options)
    this.clients.push(client)
    setImmediate(() => client.attempt())
    return client
  }

  get isUp() {
    return this.up
  }

  /** Every client loses its connection, and new attempts fail until `start`. */
  stop() {
    this.up = false
    for (const client of this.clients) client.drop()
  }

  start() {
    this.up = true
  }

  /** Publish as some other client — Home Assistant, say. */
  publish(topic: string, payload: string, retain = false) {
    this.route(topic, payload, retain, 'external')
  }

  route(topic: string, payload: string, retain: boolean, clientId: string) {
    this.log.push({ topic, payload, retain, clientId })
    if (retain) {
      if (payload === '') this.retained.delete(topic)
      else this.retained.set(topic, payload)
    }
    for (const client of this.clients) {
      if (client.connected && client.subscribedTo(topic)) {
        setImmediate(() => client.deliver(topic, payload, false))
      }
    }
  }

  /** Let pending deliveries, and anything they set off, run to completion. */
  async settle(rounds = 10) {
    for (let index = 0; index < rounds; index++) {
      await new Promise((resolve) => setImmediate(resolve))
    }
  }

  json(topic: string): Record<string, unknown> | undefined {
    const raw = this.retained.get(topic)
    return raw === undefined ? undefined : JSON.parse(raw)
  }
}

export class FakeMqttClient implements MqttClientLike {
  connected = false
  attempts = 0
  private ended = false
  private readonly filters = new Set<string>()
  private readonly listeners = {
    connect: [] as (() => void)[],
    close: [] as (() => void)[],
    error: [] as ((err: Error) => void)[],
    message: [] as ((topic: string, payload: string, retained: boolean) => void)[],
  }

  constructor(
    private readonly broker: FakeMqttBroker,
    readonly options: MqttConnectOptions,
  ) {}

  attempt() {
    if (this.ended) return
    this.attempts += 1
    if (!this.broker.isUp) {
      for (const listener of this.listeners.error) listener(new Error('connect ECONNREFUSED'))
      for (const listener of this.listeners.close) listener()
      return
    }
    this.connected = true
    for (const listener of this.listeners.connect) listener()
  }

  /** The connection goes without a goodbye, so the will fires. */
  drop() {
    if (!this.connected) return
    this.connected = false
    this.filters.clear()
    this.broker.route(this.options.will.topic, this.options.will.payload, true, 'will')
    for (const listener of this.listeners.close) listener()
  }

  subscribedTo(topic: string) {
    return [...this.filters].some((filter) => topicMatches(filter, topic))
  }

  deliver(topic: string, payload: string, retained: boolean) {
    if (!this.connected) return
    for (const listener of this.listeners.message) listener(topic, payload, retained)
  }

  onConnect(listener: () => void) {
    this.listeners.connect.push(listener)
  }

  onClose(listener: () => void) {
    this.listeners.close.push(listener)
  }

  onError(listener: (err: Error) => void) {
    this.listeners.error.push(listener)
  }

  onMessage(listener: (topic: string, payload: string, retained: boolean) => void) {
    this.listeners.message.push(listener)
  }

  publish(topic: string, payload: string, options: { retain: boolean }) {
    if (!this.connected) return
    this.broker.route(topic, payload, options.retain, this.options.clientId)
  }

  subscribe(topics: string[]) {
    for (const filter of topics) {
      this.filters.add(filter)
      for (const [topic, payload] of this.broker.retained) {
        if (topicMatches(filter, topic)) setImmediate(() => this.deliver(topic, payload, true))
      }
    }
  }

  reconnect() {
    setImmediate(() => this.attempt())
  }

  async end() {
    this.ended = true
    this.connected = false
  }
}

/** MQTT filter matching, `+` for one level and a trailing `#` for the rest. */
export function topicMatches(filter: string, topic: string): boolean {
  const filterLevels = filter.split('/')
  const topicLevels = topic.split('/')
  for (let index = 0; index < filterLevels.length; index++) {
    const level = filterLevels[index]
    if (level === '#') return true
    if (index >= topicLevels.length) return false
    if (level !== '+' && level !== topicLevels[index]) return false
  }
  return filterLevels.length === topicLevels.length
}
