import { Controller } from "@hotwired/stimulus"

// Rewrites a server-rendered UTC time (see ApplicationHelper#local_time) into
// the browser's time zone, the one the charts use, followed by the zone's name.
// With an `until` value it shows a range, "01:40–01:55 GMT+1". The digits are
// laid out like the server's, whatever the browser's locale.
export default class extends Controller {
  static values = { format: String, until: String }

  connect() {
    // A morphing auto-refresh puts the server's UTC text back.
    this.apply = () => this.render()
    document.addEventListener("turbo:morph", this.apply)
    this.render()
  }

  disconnect() {
    document.removeEventListener("turbo:morph", this.apply)
  }

  render() {
    const from = new Date(this.element.getAttribute("datetime"))
    let text = clock(from, this.formatValue)
    let zone = zoneName(from)
    if (this.untilValue) {
      const to = new Date(this.untilValue)
      // A range across a daylight saving change names both offsets.
      if (zoneName(to) !== zone) text += ` ${zone}`
      text += `–${clock(to, "minute")}`
      zone = zoneName(to)
    }
    this.element.textContent = `${text} ${zone}`
  }
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

// The formats of ApplicationHelper::CLOCK_FORMATS.
function clock(d, format) {
  const pad = (n, width = 2) => String(n).padStart(width, "0")
  const minute = `${pad(d.getHours())}:${pad(d.getMinutes())}`
  const time = `${minute}:${pad(d.getSeconds())}`
  const monthDay = `${pad(d.getMonth() + 1)}-${pad(d.getDate())}`
  const dateTime = `${d.getFullYear()}-${monthDay} ${time}`
  switch (format) {
    case "minute": return minute
    case "day_minute": return `${MONTHS[d.getMonth()]} ${d.getDate()} ${minute}`
    case "day_time": return `${MONTHS[d.getMonth()]} ${d.getDate()} ${time}`
    case "month_time": return `${monthDay} ${time}`
    case "full_date_minute": return `${MONTHS[d.getMonth()]} ${d.getDate()}, ${d.getFullYear()} ${minute}`
    case "date_time": return dateTime
    case "date_time_ms": return `${dateTime}.${pad(d.getMilliseconds(), 3)}`
    default: return time
  }
}

// The zone's short name at that instant ("GMT+1", "EST", "UTC"), so summer and
// winter times each get their own.
function zoneName(d) {
  return new Intl.DateTimeFormat("en-US", { timeZoneName: "short" }).formatToParts(d).find((p) => p.type === "timeZoneName").value
}
