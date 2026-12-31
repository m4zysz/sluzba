'use strict';
// Żadnych treści grafiku, nazwisk ani dowolnych linków z komunikatu push.
self.addEventListener('push', event => {
  const test = event.data?.text() === 'sluzba-test';
  event.waitUntil(self.registration.showNotification(test ? 'SŁUŻBA! · Test' : 'SŁUŻBA!', {
    body: test ? 'Powiadomienia z serwera działają na tym urządzeniu.' : 'Masz nowe powiadomienie. Otwórz aplikację, aby zobaczyć szczegóły.',
    tag: test ? 'sluzba-test' : 'sluzba', renotify: true, lang: 'pl'
  }));
});
self.addEventListener('notificationclick', event => {
  event.notification.close();
  event.waitUntil((async () => {
    const root = new URL(self.registration.scope);
    for (const client of await self.clients.matchAll({type:'window',includeUncontrolled:true})) {
      const url = new URL(client.url);
      if (url.origin===root.origin && [root.pathname,root.pathname+'index.html'].includes(url.pathname)) {
        await client.focus();
        client.postMessage({type:'sluzba-open-alerts'});
        return;
      }
    }
    await self.clients.openWindow(new URL('./?powiadomienia=1',root).href);
  })());
});
