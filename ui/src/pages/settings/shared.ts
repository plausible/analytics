// Tracker options use CE's tracker_script_configuration field names; the last item is the legacy script file part.
export const EXTENSIONS: [string, string, string, string][] = [
  ['hash_based_routing', 'Hash-based routing', 'For single-page apps that use #/ URLs', 'hash'],
  ['outbound_links', 'Outbound links', 'Clicks to other sites', 'outbound-links'],
  ['file_downloads', 'File downloads', 'PDF, zip, dmg and other files', 'file-downloads'],
  ['form_submissions', 'Form submissions', 'Count forms that are sent', 'form-submissions'],
  ['track_404_pages', '404 pages', 'Find broken links', ''],
  ['tagged_events', 'Tagged events', 'Clicks on elements with a CSS class', 'tagged-events'],
  ['revenue_tracking', 'Revenue', 'Attach amounts to custom events', 'revenue'],
  ['pageview_props', 'Pageview properties', 'Custom properties on every pageview', 'pageview-props'],
];
export function snippet(domain: string, ext: Record<string, unknown>) {
  if (typeof ext.script_url === 'string' && ext.script_url) return `<script async src="${ext.script_url}"></script>\n<script>\n  window.plausible=window.plausible||function(){(plausible.q=plausible.q||[]).push(arguments)},plausible.init=plausible.init||function(i){plausible.o=i||{}};\n  plausible.init()\n</script>`;
  const parts = ['script', ...EXTENSIONS.filter(([k, , , f]) => ext[k] && f).map(([, , , f]) => f)];
  let s = `<script defer data-domain="${domain}" src="${location.origin}/js/${parts.join('.')}.js"></script>`;
  if (ext.track_404_pages || ext.tagged_events || ext.revenue_tracking || ext.pageview_props) s += `\n<script>window.plausible = window.plausible || function() { (window.plausible.q = window.plausible.q || []).push(arguments) }</script>`;
  return s;
}
let tzCache: string[] | null = null;
export function TIMEZONES(): string[] {
  if (!tzCache) { try { tzCache = (Intl as unknown as { supportedValuesOf: (k: string) => string[] }).supportedValuesOf('timeZone'); } catch { tzCache = ['UTC']; } if (!tzCache.includes('UTC')) tzCache.unshift('UTC'); }
  return tzCache;
}
