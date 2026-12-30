export type Report = { readonly title?: string, readonly events: readonly string[] };
type Summary = { kind: "missing" } | { kind: "ready", report: Report };

export function summary(report: Report): Summary {
  if (report.title === undefined) return { kind: "missing" };
  return { kind: "ready", report };
}
