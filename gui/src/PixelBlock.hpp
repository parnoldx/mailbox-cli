#pragma once

#include <QWebEngineUrlRequestInterceptor>
#include <QPointer>
#include <QStringList>
#include <atomic>

class QQuickWebEngineProfile;

// PixelBlock drops the requests an HTML mail makes to phone home: 1x1 beacons,
// open-tracking endpoints and the usual analytics hosts. It never blocks the
// message's own inline data: images, so legitimate mail still renders.
//
// `blocked` counts hits since the last reset so the reader can show a badge.
class PixelBlock : public QWebEngineUrlRequestInterceptor {
    Q_OBJECT
    Q_PROPERTY(int blocked READ blocked NOTIFY blockedChanged)

public:
    explicit PixelBlock(QObject *parent = nullptr);
    ~PixelBlock() override;

    int blocked() const { return m_blocked; }
    Q_INVOKABLE void reset();

    // Lazily creates a shared off-the-record profile for mail and feed views
    // (no disk cookies or persistent cache across messages) with this
    // interceptor installed. Deferred until the first web view mounts so the
    // Inbox pays no Chromium start-up cost.
    Q_INVOKABLE QQuickWebEngineProfile *mailProfile();

    // Install this interceptor on the default WebEngine profile as well, as a
    // backstop. Idempotent and cheap to call again.
    Q_INVOKABLE void arm();

    void interceptRequest(QWebEngineUrlRequestInfo &info) override;

signals:
    void blockedChanged();

private:
    bool m_armed{false};
    QPointer<QQuickWebEngineProfile> m_profile;
    // interceptRequest runs on the WebEngine IO thread while blocked() is read
    // and reset() runs on the GUI thread, so the counter is atomic.
    std::atomic<int> m_blocked{0};
    QStringList m_hosts;   // substring match against the request host
    QStringList m_paths;   // substring match against the request path
};
