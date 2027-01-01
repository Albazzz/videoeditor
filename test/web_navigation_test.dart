import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video/services/web_navigation.dart';

void main() {
  final page = Uri.parse('https://phim.example/watch/1');

  test('same-site and non-http navigations are always allowed', () {
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://sub.phim.example/watch/2'),
        page: page,
        fromMainFrame: true,
        type: NavigationType.OTHER,
        hasGesture: false,
        trusted: false,
        recentVisibleTap: false,
        allowedSites: const {},
      ),
      NavVerdict.allow,
    );
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('about:blank'),
        page: page,
        fromMainFrame: false,
        type: NavigationType.OTHER,
        hasGesture: false,
        trusted: false,
        recentVisibleTap: false,
        allowedSites: const {},
      ),
      NavVerdict.allow,
    );
  });

  test('known advert hosts are always blocked', () {
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://ads.doubleclick.net/click'),
        page: page,
        fromMainFrame: true,
        type: NavigationType.LINK_ACTIVATED,
        hasGesture: true,
        trusted: true,
        recentVisibleTap: true,
        allowedSites: const {'doubleclick.net'},
      ),
      NavVerdict.block,
    );
  });

  test('scripted location redirects without visible tap are blocked', () {
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://scam.other/offer'),
        page: page,
        fromMainFrame: true,
        type: NavigationType.OTHER,
        hasGesture: false,
        trusted: false,
        recentVisibleTap: false,
        allowedSites: const {},
      ),
      NavVerdict.block,
    );
  });

  test('visible link taps allow cross-site navigation on iOS and Android', () {
    // iOS LINK_ACTIVATED passes without waiting for JS vsubTap.
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://result.example/movie'),
        page: page,
        fromMainFrame: true,
        type: NavigationType.LINK_ACTIVATED,
        hasGesture: null,
        trusted: false,
        recentVisibleTap: false,
        allowedSites: const {},
      ),
      NavVerdict.allow,
    );
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://result.example/movie'),
        page: page,
        fromMainFrame: true,
        type: null,
        hasGesture: true,
        trusted: false,
        recentVisibleTap: true,
        allowedSites: const {},
      ),
      NavVerdict.allow,
    );
    // Without a recent visible tap on Android (type == null), gesture alone blocks.
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://result.example/movie'),
        page: page,
        fromMainFrame: true,
        type: null,
        hasGesture: true,
        trusted: false,
        recentVisibleTap: false,
        allowedSites: const {},
      ),
      NavVerdict.block,
    );
  });

  test('child frames cannot redirect top window to another site', () {
    expect(
      decideMainFrameNavigation(
        target: Uri.parse('https://hijack.other/'),
        page: page,
        fromMainFrame: false,
        type: NavigationType.OTHER,
        hasGesture: true,
        trusted: true,
        recentVisibleTap: true,
        allowedSites: const {},
      ),
      NavVerdict.block,
    );
  });

  test(
    'trusted chain, history, reload, form submit, login and allowedSites work',
    () {
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://cdn-redirect.other/'),
          page: page,
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: true,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.allow,
      );
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://other.site/x'),
          page: page,
          fromMainFrame: true,
          type: NavigationType.BACK_FORWARD,
          hasGesture: null,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.allow,
      );
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://accounts.google.com/o/oauth2/v2/auth'),
          page: page,
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.allow,
      );
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://partner.example/video'),
          page: page,
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {'partner.example'},
        ),
        NavVerdict.allow,
      );
    },
  );

  test(
    'shouldBlockCreateWindow blocks cross-site popups even with adBlock off',
    () {
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('https://bcd.other/landing'),
          page: page,
          adBlock: false,
          blockRedirects: true,
        ),
        isTrue,
      );
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('about:blank'),
          page: page,
          adBlock: false,
          blockRedirects: true,
        ),
        isTrue,
      );
      expect(
        shouldBlockCreateWindow(
          target: null,
          page: page,
          adBlock: false,
          blockRedirects: true,
        ),
        isTrue,
      );
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('https://sub.phim.example/watch/2'),
          page: page,
          adBlock: false,
          blockRedirects: true,
        ),
        isFalse,
      );
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('https://accounts.google.com/o/oauth2/v2/auth'),
          page: page,
          adBlock: false,
          blockRedirects: true,
        ),
        isFalse,
      );
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('https://partner.example/open'),
          page: page,
          adBlock: false,
          blockRedirects: true,
          allowedSites: const {'partner.example'},
        ),
        isFalse,
      );
      expect(
        shouldBlockCreateWindow(
          target: Uri.parse('https://bcd.other/landing'),
          page: page,
          adBlock: false,
          blockRedirects: false,
        ),
        isFalse,
      );
    },
  );

  test(
    'isRedirectChainTrusted rejects pre-commit scripted redirects on Android/Windows',
    () {
      expect(
        isRedirectChainTrusted(
          chainActive: true,
          fromMainFrame: true,
          isRedirect: false,
          page: page,
        ),
        isFalse,
      );
      expect(
        isRedirectChainTrusted(
          chainActive: true,
          fromMainFrame: true,
          isRedirect: true,
          page: page,
        ),
        isTrue,
      );
      expect(
        isRedirectChainTrusted(
          chainActive: true,
          fromMainFrame: true,
          isRedirect: null,
          page: page,
        ),
        isTrue,
      );
      expect(
        isRedirectChainTrusted(
          chainActive: true,
          fromMainFrame: true,
          isRedirect: false,
          page: Uri.parse('https://www.google.com/url?q=https://phim.example'),
        ),
        isTrue,
      );
      expect(
        shouldArmRedirectChain(
          target: Uri.parse('https://other.example/'),
          page: page,
          isForMainFrame: true,
          type: NavigationType.BACK_FORWARD,
        ),
        isFalse,
      );
    },
  );

  test(
    'BlockedPopupTracker marks, cancels, and clears both URLs and blanks',
    () {
      final tracker = BlockedPopupTracker();
      final popup = Uri.parse('https://dadgah.org/4/abc');
      expect(tracker.isBlocked(popup.toString()), isFalse);
      tracker.mark(popup);
      expect(tracker.isBlocked(popup.toString()), isTrue);
      tracker.clear(popup.toString());
      expect(tracker.isBlocked(popup.toString()), isFalse);

      tracker.mark(Uri.parse('about:blank'));
      expect(tracker.isBlocked('about:blank'), isTrue);
      expect(tracker.isBlocked(''), isTrue);
      tracker.clear('about:blank');
      expect(tracker.isBlocked('about:blank'), isFalse);
    },
  );
}
