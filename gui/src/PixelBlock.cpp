#include "PixelBlock.hpp"

#include <QUrl>
#include <QCoreApplication>
#include <QTimer>
#include <QWebEngineProfile>
#include <QtWebEngineQuick/QQuickWebEngineProfile>

PixelBlock::PixelBlock(QObject *parent)
    : QWebEngineUrlRequestInterceptor(parent)
{
    // The profile keeps only a raw pointer to its interceptor, and it is gone
    // before our destructor runs (the app deletes us after WebEngine teardown).
    // Uninstall while Chromium is still alive.
    connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        if (m_profile)
            m_profile->setUrlRequestInterceptor(nullptr);
        if (m_armed) {
            m_armed = false;
            QWebEngineProfile::defaultProfile()->setUrlRequestInterceptor(nullptr);
        }
    });

    // Pure analytics / open-tracking hosts. Kept deliberately tight so that a
    // newsletter's real images and CDN assets still load.
    // Keep in step with internal/trackers: named ESPs plus generic open paths.
    m_hosts = {
        "doubleclick.net", "google-analytics.com", "googletagmanager.com",
        "hs-analytics.net", "mixpanel.com", "segment.io", "segment.com",
        "amplitude.com", "matomo.", "piwik.", "stats.g.doubleclick",
        "email.mg.", "sendgrid.net/wf/open", "list-manage.com/track",
        "mailchimp.com/track", "click.e.", "trk.", "/open.aspx",
        "awstrack.me", "t.hubspotemail.net", "t.hubspotfree.net",
        "track.hubspot.com", "mandrillapp.com/track", "pstmrk.it/open",
        "email.mailgun.net/o/", "track.mailgun.org", "mjt.lu/oo",
        "mailtrack.io/trace", "mltrk.io/pixel", "emltrk.com",
        "go.pardot.com/l/", "exct.net/open.aspx", "t.yesware.com",
        "email.substack.com/o", "r.superhuman.com", "via.intercom.io/o",
        "trk.klclick.com", "linkedin.com/emimp/", "getmailspring.com/open",
        "mailfoogae.appspot.com", "yamm-track.appspot", "polymail.io/track",
        "contactmonkey.com/api/v1/tracker", "openrate.aweber.com",
        "sendibt1.com", "sendibt2.com", "sendibm1.com",
    };
    // Path shapes that only ever mean "someone opened this".
    m_paths = {
        "/wf/open", "/o/eJ", "/e/open", "/ea/open", "/oo/", "/open.php",
        "/track/open", "/trackopen", "/pixel", "/px.gif", "/beacon",
        "/impression", "/piwik", "/matomo", "/collect?", "1x1.png",
        "1x1.gif", "spacer.gif", "blank.gif", "/detectblocker",
        "/email_opened", "/o.gif", "/pixel.gif", "/ut.php",
    };
}

PixelBlock::~PixelBlock()
{
    // Fallback only: aboutToQuit already disarmed us while the profile was
    // still alive. Reaching here with m_armed set means quit never ran.
    if (m_profile)
        m_profile->setUrlRequestInterceptor(nullptr);
    if (m_armed)
        QWebEngineProfile::defaultProfile()->setUrlRequestInterceptor(nullptr);
}

QQuickWebEngineProfile *PixelBlock::mailProfile()
{
    if (!m_profile) {
        m_profile = new QQuickWebEngineProfile(this);
        m_profile->setOffTheRecord(true);
        m_profile->setHttpCacheType(QQuickWebEngineProfile::MemoryHttpCache);
        m_profile->setPersistentCookiesPolicy(QQuickWebEngineProfile::NoPersistentCookies);
        m_profile->setUrlRequestInterceptor(this);
    }
    return m_profile;
}

void PixelBlock::arm()
{
    mailProfile();
    if (m_armed)
        return;
    m_armed = true;
    QWebEngineProfile::defaultProfile()->setUrlRequestInterceptor(this);
}

void PixelBlock::reset()
{
    if (m_blocked == 0)
        return;
    m_blocked = 0;
    emit blockedChanged();
}

void PixelBlock::interceptRequest(QWebEngineUrlRequestInfo &info)
{
    const QUrl url = info.requestUrl();
    const QString scheme = url.scheme().toLower();

    // The message's own content and bundled resources are always fine.
    if (scheme == "data" || scheme == "qrc" || scheme == "about")
        return;

    const auto type = info.resourceType();
    // Main-frame navigations (clicks, dropped files, feed: actions) are
    // strictly gated in each WebEngineView's onNavigationRequested handler.
    if (type == QWebEngineUrlRequestInfo::ResourceTypeMainFrame)
        return;

    // Never allow untrusted email HTML to load local files as subresources.
    if (scheme == "file") {
        info.block(true);
        return;
    }

    // Active, framing, worker, and background network subresources have no
    // legitimate role in rendering email and can bypass CSP or leak opens.
    const bool alwaysBlock =
        type == QWebEngineUrlRequestInfo::ResourceTypeSubFrame ||
        type == QWebEngineUrlRequestInfo::ResourceTypeScript ||
        type == QWebEngineUrlRequestInfo::ResourceTypeXhr ||
        type == QWebEngineUrlRequestInfo::ResourceTypePing ||
        type == QWebEngineUrlRequestInfo::ResourceTypeObject ||
        type == QWebEngineUrlRequestInfo::ResourceTypePluginResource ||
        type == QWebEngineUrlRequestInfo::ResourceTypeWorker ||
        type == QWebEngineUrlRequestInfo::ResourceTypeSharedWorker ||
        type == QWebEngineUrlRequestInfo::ResourceTypeServiceWorker ||
        type == QWebEngineUrlRequestInfo::ResourceTypePrefetch ||
        type == QWebEngineUrlRequestInfo::ResourceTypeCspReport ||
        type == QWebEngineUrlRequestInfo::ResourceTypeWebSocket ||
        type == QWebEngineUrlRequestInfo::ResourceTypeNavigationPreloadMainFrame ||
        type == QWebEngineUrlRequestInfo::ResourceTypeNavigationPreloadSubFrame ||
        type == QWebEngineUrlRequestInfo::ResourceTypeJson;

    if (alwaysBlock) {
        info.block(true);
        ++m_blocked;
        QTimer::singleShot(0, this, [this] { emit blockedChanged(); });
        return;
    }

    const bool checkTrackers =
        type == QWebEngineUrlRequestInfo::ResourceTypeImage ||
        type == QWebEngineUrlRequestInfo::ResourceTypeStylesheet ||
        type == QWebEngineUrlRequestInfo::ResourceTypeMedia ||
        type == QWebEngineUrlRequestInfo::ResourceTypeFontResource ||
        type == QWebEngineUrlRequestInfo::ResourceTypeSubResource ||
        type == QWebEngineUrlRequestInfo::ResourceTypeFavicon;

    if (!checkTrackers)
        return;

    const QString host = url.host().toLower();
    const QString path = url.path().toLower();
    const QString full = url.toString().toLower();

    bool hit = false;
    for (const QString &h : m_hosts)
        if (host.contains(h) || full.contains(h)) { hit = true; break; }
    if (!hit)
        for (const QString &p : m_paths)
            if (path.contains(p) || full.contains(p)) { hit = true; break; }

    if (hit) {
        info.block(true);
        ++m_blocked;
        // Coalesce the notify: a page load fires many requests at once.
        QTimer::singleShot(0, this, [this] { emit blockedChanged(); });
    }
}
