/// Shared application branding sent to external APIs and cloud storage
/// (never used for browser WebView or video stream scrapers).
const kAppName = 'Aicall';
const kAppVersion = '1.0.0';

String appUserAgent() => '$kAppName/$kAppVersion';
