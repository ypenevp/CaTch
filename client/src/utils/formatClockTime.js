export function formatShortDate(date) {
  return new Date(date).toLocaleDateString([], { day: "numeric", month: "short", year: "numeric" });
}

export function formatHourMinute(date) {
  return new Date(date).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" });
}

export function formatClockTime(date) {
  return new Date(date).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" });
}
