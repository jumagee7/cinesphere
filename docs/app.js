/* Vyro download links — always point at the newest GitHub release.
 *
 * Asset names embed the version (Vyro-X.Y.Z-arm64-v8a.apk), so we can't use
 * the static /releases/latest/download/<name> shortcut. Instead we query the
 * latest release once and wire each button to the matching asset.
 */
(function () {
  'use strict';

  var API = 'https://api.github.com/repos/jumagee7/cinesphere/releases/latest';

  var links = {
    tvArm64: document.getElementById('dl-tv-arm64'),
    tvV7a: document.getElementById('dl-tv-v7a'),
    mobileArm64: document.getElementById('dl-mobile-arm64'),
    mobileV7a: document.getElementById('dl-mobile-v7a'),
  };
  var versionNote = document.getElementById('version-note');

  function assetFor(assets, needle) {
    for (var i = 0; i < assets.length; i++) {
      if (assets[i].name.indexOf(needle) !== -1) return assets[i].browser_download_url;
    }
    return null;
  }

  function wire(el, url) {
    if (!el || !url) return;
    el.href = url;
    el.dataset.wired = '1';
    el.classList.remove('pending');
  }

  function markUnavailable() {
    var anyMissing = false;
    Object.keys(links).forEach(function (k) {
      var el = links[k];
      if (el && !el.dataset.wired) {
        anyMissing = true;
        el.classList.add('pending');
        el.removeAttribute('href');
        el.textContent = 'Download unavailable';
      }
    });
    if (anyMissing && versionNote) {
      versionNote.textContent =
        'Some downloads unavailable — grab the APKs from the releases page.';
    }
    return anyMissing;
  }

  fetch(API, { headers: { Accept: 'application/vnd.github+json' } })
    .then(function (res) {
      if (!res.ok) throw new Error('HTTP ' + res.status);
      return res.json();
    })
    .then(function (release) {
      var assets = release.assets || [];
      var arm64 = assetFor(assets, 'arm64-v8a');
      var v7a = assetFor(assets, 'armeabi-v7a');

      wire(links.tvArm64, arm64);
      wire(links.mobileArm64, arm64);
      wire(links.tvV7a, v7a);
      wire(links.mobileV7a, v7a);

      if (!markUnavailable() && versionNote) {
        versionNote.textContent = 'Latest release: ' + release.tag_name;
      }
    })
    .catch(function () {
      markUnavailable();
      if (versionNote) {
        versionNote.textContent =
          'Could not reach GitHub — grab the APK from the releases page instead.';
      }
    });
})();
