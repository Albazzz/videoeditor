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

  test(
    'strict domain lock blocks cross-site links and forms on non-Google sites while allowing Google Search',
    () {
      final google = Uri.parse('https://www.google.com/search?q=phim');
      final regionalGoogle = Uri.parse(
        'https://www.google.com.vn/search?q=phim',
      );
      final googleUrl = Uri.parse(
        'https://www.google.com/url?q=https://result.example/movie',
      );

      // Leaving Google Search via user tap works on both iOS and Android.
      for (final g in [google, regionalGoogle]) {
        expect(
          decideMainFrameNavigation(
            target: Uri.parse('https://result.example/movie'),
            page: g,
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
            page: g,
            fromMainFrame: true,
            type: null,
            hasGesture: true,
            trusted: false,
            recentVisibleTap: true,
            allowedSites: const {},
          ),
          NavVerdict.allow,
        );
      }

      // Switching between regional Google domains is allowed.
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://www.google.com.vn/search?q=phim'),
          page: google,
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.allow,
      );

      // Google /url interstitial allows only when url/q resolves to a valid host.
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://result.example/movie'),
          page: googleUrl,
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
          target: Uri.parse('https://result.example/movie'),
          page: Uri.parse(
            'https://www.google.com/url?url=&q=https://result.example/movie',
          ),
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
          target: Uri.parse('https://unrequested.other/scam'),
          page: googleUrl,
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.block,
      );
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://unrequested.other/scam'),
          page: Uri.parse('https://www.google.com/url?sa=t'),
          fromMainFrame: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          trusted: false,
          recentVisibleTap: false,
          allowedSites: const {},
        ),
        NavVerdict.block,
      );

      // On a regular site, cross-site links (iOS & Android), form submits, and
      // gesture+vsubTap are all blocked under strict tab domain locking.
      for (final (type, gesture, tap) in [
        (NavigationType.LINK_ACTIVATED, null, false),
        (NavigationType.FORM_SUBMITTED, true, false),
        (NavigationType.FORM_RESUBMITTED, true, false),
        (null, true, true),
        (null, true, false),
      ]) {
        expect(
          decideMainFrameNavigation(
            target: Uri.parse('https://result.example/movie'),
            page: page,
            fromMainFrame: true,
            type: type,
            hasGesture: gesture,
            trusted: false,
            recentVisibleTap: tap,
            allowedSites: const {},
          ),
          NavVerdict.block,
        );
      }
    },
  );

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
    'trusted navigation, history, reload, SSO login and allowedSites work',
    () {
      expect(
        decideMainFrameNavigation(
          target: Uri.parse('https://www.phim.example/watch/1'),
          page: Uri.parse('https://www.google.com/search?q=phim'),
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
          target: Uri.parse('https://other.site/x'),
          page: page,
          fromMainFrame: true,
          type: NavigationType.RELOAD,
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
    'PendingNavigationTrust allows same-site upgrades, SSO return, and Google /url hops while blocking cross-site 30x redirects',
    () {
      final trust = PendingNavigationTrust();
      trust.arm('http://phim.example/watch/1');

      // Exact URL and same-site www/https upgrades pass before commit.
      expect(
        trust.isTrusted(
          Uri.parse('https://www.phim.example/watch/1'),
          fromMainFrame: true,
        ),
        isTrue,
      );
      // Cross-site 30x hop before commit is rejected.
      expect(
        trust.isTrusted(
          Uri.parse('https://mirror.other/watch'),
          fromMainFrame: true,
        ),
        isFalse,
      );

      trust.clear();
      expect(
        trust.isTrusted(
          Uri.parse('https://www.phim.example/watch/1'),
          fromMainFrame: true,
        ),
        isFalse,
      );

      // Google /url search result arming trusts its target destination, not scam sites.
      trust.arm('https://www.google.com/url?q=https://result.example/watch');
      expect(
        trust.isTrusted(
          Uri.parse('https://result.example/watch'),
          fromMainFrame: true,
        ),
        isTrue,
      );
      expect(
        trust.isTrusted(
          Uri.parse('https://dadgah.org/4/abc'),
          fromMainFrame: true,
        ),
        isFalse,
      );

      // SSO step out + return back to the originating site works while leaving
      // unrelated sites locked.
      final allowedSites = <String>{};
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://accounts.google.com/o/oauth2/v2/auth'),
          page: page,
          isForMainFrame: true,
          fromMainFrame: true,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isTrue,
      );
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://phim.example/oauth/callback'),
          page: Uri.parse('https://accounts.google.com/o/oauth2/v2/auth'),
          isForMainFrame: true,
          fromMainFrame: true,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isTrue,
      );
      // From another unrelated site, phim.example is no longer treated as SSO return.
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://phim.example/watch/1'),
          page: Uri.parse('https://other.site/'),
          isForMainFrame: true,
          fromMainFrame: true,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isFalse,
      );
      // Facebook SSO login endpoints pass, while non-login pages, plugins,
      // pixels, and outbound l.facebook.com shims stay blocked.
      for (final fbLogin in [
        'https://www.facebook.com/v18.0/dialog/oauth?client_id=123',
        'https://m.facebook.com/login.php?next=https://phim.example',
      ]) {
        expect(
          evaluateMainFrameAction(
            target: Uri.parse(fbLogin),
            page: page,
            isForMainFrame: true,
            fromMainFrame: true,
            blockRedirects: true,
            type: NavigationType.OTHER,
            hasGesture: false,
            recentVisibleTap: false,
            pendingTrust: trust,
            allowedSites: allowedSites,
          ),
          isTrue,
        );
      }
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://phim.example/oauth/fb'),
          page: Uri.parse('https://www.facebook.com/login.php'),
          isForMainFrame: true,
          fromMainFrame: true,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isTrue,
      );
      for (final fbNonLogin in [
        'https://www.facebook.com/some-fanpage',
        'https://www.facebook.com/plugins/like.php',
        'https://l.facebook.com/l.php?u=https://scam.other',
        'https://pixel.facebook.com/tr',
      ]) {
        expect(
          decideMainFrameNavigation(
            target: Uri.parse(fbNonLogin),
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
        expect(
          shouldBlockCreateWindow(
            target: Uri.parse(fbNonLogin),
            page: page,
            adBlock: false,
            blockRedirects: true,
          ),
          isTrue,
        );
      }
      // Manual clearSso() revokes remembered origin before visiting another site.
      trust.clearSso();
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://phim.example/watch/1'),
          page: Uri.parse('https://www.facebook.com/login.php'),
          isForMainFrame: true,
          fromMainFrame: true,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isFalse,
      );
      // Subframe player embeds stay unaffected.
      expect(
        evaluateMainFrameAction(
          target: Uri.parse('https://player.cdn.other/embed.html'),
          page: page,
          isForMainFrame: false,
          fromMainFrame: false,
          blockRedirects: true,
          type: NavigationType.OTHER,
          hasGesture: false,
          recentVisibleTap: false,
          pendingTrust: trust,
          allowedSites: allowedSites,
        ),
        isTrue,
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
          target: Uri.parse(
            'https://www.facebook.com/dialog/oauth?client_id=1',
          ),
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
