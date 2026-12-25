import 'package:flutter/foundation.dart';

/// A page another screen wants opened in the browser tab (the subtitle
/// store's "open page" button). The home screen switches to the browser
/// and the browser loads it.
final openPageRequest = ValueNotifier<String?>(null);

/// Cloud and computer videos are not web pages: they open in the player.
bool isMediaPage(String url) =>
    url.startsWith('vsub-cloud:') || url.startsWith('vsub-pc:');

/// Set by the home screen: plays a cloud or computer video.
void Function(String page, {bool resume})? mediaPageOpener;

void requestOpenPage(String url) {
  if (isMediaPage(url)) {
    mediaPageOpener?.call(url, resume: takeResume(url));
    return;
  }
  // Re-set even when unchanged, so the same page can be opened again.
  openPageRequest.value = null;
  openPageRequest.value = url;
}

/// A page's address without the part after # ("#t=30"), except a
/// route ("#/tap-2", "#!/ep/2"), which names another video.
String pageKeyOf(String page) {
  if (isMediaPage(page)) return page;
  final uri = Uri.tryParse(page);
  if (uri == null) return page;
  final f = uri.fragment;
  if (f.startsWith('/') || f.startsWith('!')) return uri.toString();
  return uri.removeFragment().toString();
}

/// What the user asked for a page, until its video plays. Forgotten after a
/// while: a page opened much later is only being watched.
class _Asked {
  final _at = <String, DateTime>{};
  void add(String page) => _at[pageKeyOf(page)] = DateTime.now();
  bool has(String page) {
    final at = _at[pageKeyOf(page)];
    return at != null && DateTime.now().difference(at) < askedPageLasts;
  }

  bool take(String page) {
    final at = _at.remove(pageKeyOf(page));
    return at != null && DateTime.now().difference(at) < askedPageLasts;
  }
}

@visibleForTesting
Duration askedPageLasts = const Duration(hours: 2);

final _resume = _Asked();

/// "Làm tiếp" from the subtitle store: open the page and carry on making
/// subtitles once its video plays (the browser asks [takeResume]).
void requestResume(String page) {
  _resume.add(page);
  requestOpenPage(page);
}

/// True once for a page the user asked to carry on.
bool takeResume(String page) => _resume.take(page);

/// Whether [page] was asked to carry on and has not begun yet.
bool resumeWaits(String page) => _resume.has(page);

final _restart = _Asked();

/// "Làm lại từ đầu": like [requestResume], after the old subtitles were
/// put aside; the page also stops showing the old lines it may still have.
void requestRestart(String page) {
  _restart.add(page);
  requestResume(page);
}

/// True once for a page whose subtitles start over.
bool takeRestart(String page) => _restart.take(page);

/// Several pages at once (picked in a list): the first opens in front,
/// the others in background tabs.
final openPagesRequest = ValueNotifier<List<String>?>(null);

void requestOpenPages(List<String> urls) {
  final media = urls.where(isMediaPage).toList();
  final web = urls.where((u) => !isMediaPage(u)).toList();
  // One player at a time: the first video plays.
  if (media.isNotEmpty) requestOpenPage(media.first);
  if (web.isEmpty) return;
  openPagesRequest.value = null;
  openPagesRequest.value = List.unmodifiable(web);
}

/// "Làm tiếp" for several films: each page opens in its own tab and
/// carries on once its film plays there.
void requestResumeAll(List<String> pages) {
  for (final page in pages) {
    _resume.add(page);
  }
  requestOpenPages(pages);
}

/// Opens the subtitle library without exposing any page in system notifications.
final openSubtitleLibrary = ValueNotifier<int>(0);
