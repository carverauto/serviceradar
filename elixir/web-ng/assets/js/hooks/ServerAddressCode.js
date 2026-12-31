// The pinned encoder is already part of the dashboard dependency graph.
// Import only its offline matrix encoder. The adjacent address is the fallback.
import {Ecc, QrCode} from "@rc-component/qrcode/es/libs/qrcodegen"

export default {
  mounted() {
    const canvas = this.el.querySelector("canvas")
    const context = canvas.getContext("2d")
    if (!context) return

    const {url} = this.el.dataset
    const code = QrCode.encodeText(url, Ecc.MEDIUM)
    const margin = 4
    const size = code.size + margin * 2
    const scale = Math.max(2, Math.floor(320 / size))
    canvas.width = canvas.height = scale * size
    context.fillStyle = "#ffffff"
    context.fillRect(0, 0, canvas.width, canvas.height)
    context.fillStyle = "#000000"
    for (let y = 0; y < code.size; y++) {
      for (let x = 0; x < code.size; x++) {
        if (code.getModule(x, y)) context.fillRect((x + margin) * scale, (y + margin) * scale, scale, scale)
      }
    }
    canvas.hidden = false
  },
}
