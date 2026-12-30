export type Report = { readonly title?: string, readonly events: readonly string[] };

export function summary(report: Report) {
  return report.title ?? "";
}
