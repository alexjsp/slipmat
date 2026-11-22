/**
 * The slice of an MQTT client the publisher uses.
 *
 * Narrow on purpose: tests drive the publisher through an in-memory broker
 * that implements just this, so `just test` needs no real broker.
 */
export type MqttClientLike = {
  readonly connected: boolean
  onConnect(listener: () => void): void
  /** The connection dropped, or an attempt to make one failed. */
  onClose(listener: () => void): void
  onError(listener: (err: Error) => void): void
  onMessage(listener: (topic: string, payload: string, retained: boolean) => void): void
  publish(topic: string, payload: string, options: { retain: boolean }): void
  subscribe(topics: string[]): void
  /** Try again with the same options. */
  reconnect(): void
  end(): Promise<void>
}

export type MqttConnectOptions = {
  url: string
  username: string | undefined
  password: string | undefined
  clientId: string
  will: { topic: string; payload: string }
}

export type MqttConnect = (options: MqttConnectOptions) => Promise<MqttClientLike>

/**
 * Connects with the `mqtt` package, imported only when MQTT is configured.
 *
 * Its own reconnect loop is turned off: it retries at a fixed interval
 * forever, which against a broker that's down for the night is a connection
 * attempt every second. The publisher reconnects with a backoff instead.
 */
export const connectWithMqttJs: MqttConnect = async (options) => {
  const { connect } = await import('mqtt')
  const client = connect(options.url, {
    clientId: options.clientId,
    username: options.username,
    password: options.password,
    clean: true,
    reconnectPeriod: 0,
    connectTimeout: 10_000,
    // Nothing is queued while offline: everything is republished on connect,
    // and a backlog of stale states replayed later would only be wrong.
    queueQoSZero: false,
    will: {
      topic: options.will.topic,
      payload: Buffer.from(options.will.payload),
      qos: 1,
      retain: true,
    },
  })

  return {
    get connected() {
      return client.connected
    },
    onConnect: (listener) => void client.on('connect', () => listener()),
    onClose: (listener) => void client.on('close', () => listener()),
    onError: (listener) => void client.on('error', listener),
    onMessage: (listener) =>
      void client.on('message', (topic, payload, packet) =>
        listener(topic, payload.toString('utf8'), packet.retain),
      ),
    publish: (topic, payload, { retain }) => {
      // The callback swallows the error a publish gets when the connection
      // drops under it; the reconnect republishes everything anyway.
      client.publish(topic, payload, { qos: 1, retain }, () => undefined)
    },
    subscribe: (topics) => {
      client.subscribe(topics, { qos: 1 }, () => undefined)
    },
    reconnect: () => void client.reconnect(),
    end: () => new Promise((resolve) => client.end(false, {}, () => resolve())),
  }
}
