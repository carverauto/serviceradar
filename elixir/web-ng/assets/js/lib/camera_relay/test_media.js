// Synthetic relay media for the camera viewer tests.

export function encodeFrame({
  sequence = 3,
  pts = 33_000_000,
  dts = 33_000_000,
  keyframe = true,
  codec = "h264",
  payloadFormat = "annexb",
  trackId = "video",
  payload,
} = {}) {
  const encoder = new TextEncoder()
  const codecBytes = encoder.encode(codec)
  const payloadFormatBytes = encoder.encode(payloadFormat)
  const trackBytes = encoder.encode(trackId)
  const mediaPayload =
    payload ||
    new Uint8Array([
      0x00,
      0x00,
      0x00,
      0x01,
      0x67,
      0x64,
      0x00,
      0x1f,
      0xac,
      0xd9,
      0x40,
      0x50,
      0x05,
      0xbb,
      0x01,
      0x10,
      0x00,
      0x00,
      0x00,
      0x01,
      0x68,
      0xee,
      0x06,
      0xf2,
      0x00,
      0x00,
      0x00,
      0x01,
      0x65,
      0x88,
      0x84,
    ])

  const totalLength =
    36 + codecBytes.length + payloadFormatBytes.length + trackBytes.length + mediaPayload.length
  const buffer = new Uint8Array(totalLength)
  const view = new DataView(buffer.buffer)

  buffer.set(encoder.encode("SRCM"), 0)
  view.setUint8(4, 1)
  view.setUint8(5, keyframe ? 0x01 : 0x00)
  view.setBigUint64(6, BigInt(sequence), false)
  view.setBigInt64(14, BigInt(pts), false)
  view.setBigInt64(22, BigInt(dts), false)
  view.setUint16(30, codecBytes.length, false)
  view.setUint16(32, payloadFormatBytes.length, false)
  view.setUint16(34, trackBytes.length, false)

  let offset = 36
  buffer.set(codecBytes, offset)
  offset += codecBytes.length
  buffer.set(payloadFormatBytes, offset)
  offset += payloadFormatBytes.length
  buffer.set(trackBytes, offset)
  offset += trackBytes.length
  buffer.set(mediaPayload, offset)

  return buffer.buffer
}

// A VideoDecoder that holds decoded pictures until the test lets them out, one
// by one, so a test controls how far the decoder is behind.
export function fakeVideoDecoder() {
  return class FakeVideoDecoder {
    static instances = []

    constructor({output, error}) {
      this.output = output
      this.error = error
      this.queue = []
      this.state = "unconfigured"
      FakeVideoDecoder.instances.push(this)
    }

    get decodeQueueSize() {
      return this.queue.length
    }

    configure() {
      this.state = "configured"
    }

    decode(chunk) {
      this.queue.push(chunk)
    }

    outputAll() {
      while (this.queue.length > 0) {
        const chunk = this.queue.shift()
        this.output({sequence: Math.round(chunk.timestamp / 33_000), codedWidth: 16, codedHeight: 9, close() {}})
      }
    }

    fail() {
      this.state = "closed"
      this.error(new Error("invented decode failure"))
    }

    close() {
      if (this.state === "closed") throw new Error("decoder already closed")
      this.state = "closed"
    }
  }
}
