import { describe, expect, it } from 'vitest'
import { loadConfig } from './config.js'

describe('loadConfig', () => {
  it('treats an empty value as unset, so the default applies', () => {
    // Docker Compose interpolates `${SLIPMAT_TZ:-}` to an empty string, and a
    // Zod default only fires on an absent key — so this used to yield a
    // timezone of '', which threw `Invalid time zone specified:` out of
    // Intl.DateTimeFormat on every scheduler tick and every rules request.
    const config = loadConfig({ SLIPMAT_TZ: '' })
    expect(config.timeZone).not.toBe('')
    expect(() => new Intl.DateTimeFormat('en-GB', { timeZone: config.timeZone })).not.toThrow()
  })

  it('still honours a real value', () => {
    expect(loadConfig({ SLIPMAT_TZ: 'Europe/London' }).timeZone).toBe('Europe/London')
  })

  it('leaves optional settings undefined rather than empty', () => {
    // `if (config.seedIp)` reads the same either way, but '' is not a seed IP
    // and should not survive as far as anything that might log or use it.
    const config = loadConfig({ SLIPMAT_SEED_IP: '', SLIPMAT_UTILITY_ZONE: '' })
    expect(config.seedIp).toBeUndefined()
    expect(config.utilityZoneId).toBeUndefined()
  })

  it('advertises over Bonjour unless told not to', () => {
    expect(loadConfig({}).bonjour).toBe(true)
    expect(loadConfig({ SLIPMAT_BONJOUR: '' }).bonjour).toBe(true)
    expect(loadConfig({ SLIPMAT_BONJOUR: '0' }).bonjour).toBe(false)
    expect(loadConfig({ SLIPMAT_BONJOUR: 'false' }).bonjour).toBe(false)
  })

  it('takes a public address without its trailing slash, and only a web one', () => {
    expect(loadConfig({}).publicUrl).toBeUndefined()
    expect(loadConfig({ SLIPMAT_PUBLIC_URL: 'https://party.example.com/' }).publicUrl).toBe(
      'https://party.example.com',
    )
    expect(() => loadConfig({ SLIPMAT_PUBLIC_URL: 'ftp://party.example.com' })).toThrow()
  })

  it('reads an empty allowlist as no extra hosts', () => {
    expect(loadConfig({ SLIPMAT_ALLOWED_HOSTS: '' }).allowedHosts).toEqual([])
  })

  it('splits and trims a real allowlist', () => {
    expect(loadConfig({ SLIPMAT_ALLOWED_HOSTS: 'a.example, b.example ' }).allowedHosts).toEqual([
      'a.example',
      'b.example',
    ])
  })

  it('defaults the port when the variable is blank', () => {
    // Blank would otherwise coerce to 0, which is a valid number and an invalid
    // port, and z.coerce would have accepted it before the min check.
    expect(loadConfig({ SLIPMAT_PORT: '' }).port).toBe(5544)
  })

  describe('mqtt', () => {
    it('stays off unless a broker URL is set', () => {
      expect(loadConfig({}).mqtt).toBeUndefined()
      expect(loadConfig({ SLIPMAT_MQTT_URL: '' }).mqtt).toBeUndefined()
    })

    it('defaults the topics for Home Assistant', () => {
      expect(loadConfig({ SLIPMAT_MQTT_URL: 'mqtt://broker:1883' }).mqtt).toEqual({
        url: 'mqtt://broker:1883',
        username: undefined,
        password: undefined,
        discoveryPrefix: 'homeassistant',
        baseTopic: 'slipmat',
      })
    })

    it('takes credentials out of the URL, so it can be logged', () => {
      const mqtt = loadConfig({ SLIPMAT_MQTT_URL: 'mqtts://ha%40home:p%2Fss@broker:8883' }).mqtt
      expect(mqtt?.url).toBe('mqtts://broker:8883')
      expect(mqtt?.username).toBe('ha@home')
      expect(mqtt?.password).toBe('p/ss')
    })

    it('prefers separately given credentials over embedded ones', () => {
      const mqtt = loadConfig({
        SLIPMAT_MQTT_URL: 'mqtt://old:creds@broker',
        SLIPMAT_MQTT_USERNAME: 'slipmat',
        SLIPMAT_MQTT_PASSWORD: 'secret',
      }).mqtt
      expect(mqtt?.username).toBe('slipmat')
      expect(mqtt?.password).toBe('secret')
    })

    it('rejects anything that is not an MQTT URL', () => {
      expect(() => loadConfig({ SLIPMAT_MQTT_URL: 'http://broker' })).toThrow(/mqtt:\/\//)
      expect(() => loadConfig({ SLIPMAT_MQTT_URL: 'broker:1883' })).toThrow()
    })

    it('rejects topics with wildcards or empty levels', () => {
      const url = { SLIPMAT_MQTT_URL: 'mqtt://broker' }
      expect(() => loadConfig({ ...url, SLIPMAT_MQTT_BASE_TOPIC: 'slip/#' })).toThrow()
      expect(() => loadConfig({ ...url, SLIPMAT_MQTT_BASE_TOPIC: '/slipmat' })).toThrow()
      expect(() => loadConfig({ ...url, SLIPMAT_MQTT_DISCOVERY_PREFIX: 'ha//x' })).toThrow()
      expect(loadConfig({ ...url, SLIPMAT_MQTT_BASE_TOPIC: 'home/slipmat' }).mqtt?.baseTopic).toBe(
        'home/slipmat',
      )
    })
  })
})
