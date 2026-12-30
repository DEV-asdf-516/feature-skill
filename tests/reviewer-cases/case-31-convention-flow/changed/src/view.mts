export function render(title: string, events: readonly string[]) {
  const misses = events.filter(event => event === "miss").length;
  return `${title} (${misses})`;
}
