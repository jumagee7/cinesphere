/* Vyro download links.
 *
 * Primary source: ./latest.json — a same-origin file updated on every
 * release, so no CORS or GitHub API rate limits. Fallback: the GitHub API
 * (asset names embed the version, so /releases/latest/download/ can't be
 * used directly).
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
      if (assets[i].name.indexOf(needle) !== -1) {
        return assets[i].browser_download_url;
      }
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

  function showVersion(text) {
    if (versionNote && !markUnavailable()) {
      versionNote.textContent = text;
    }
  }

  function applyManifest(manifest) {
    var assets = manifest.assets || {};
    wire(links.tvArm64, assets['arm64-v8a']);
    wire(links.mobileArm64, assets['arm64-v8a']);
    wire(links.tvV7a, assets['armeabi-v7a']);
    wire(links.mobileV7a, assets['armeabi-v7a']);
    showVersion('Latest release: ' + (manifest.tag || 'latest'));
  }

  function applyRelease(release) {
    var assets = release.assets || [];
    wire(links.tvArm64, assetFor(assets, 'arm64-v8a'));
    wire(links.mobileArm64, assetFor(assets, 'arm64-v8a'));
    wire(links.tvV7a, assetFor(assets, 'armeabi-v7a'));
    wire(links.mobileV7a, assetFor(assets, 'armeabi-v7a'));
    showVersion('Latest release: ' + release.tag_name);
  }

  function fail() {
    markUnavailable();
    if (versionNote) {
      versionNote.textContent =
        'Could not reach GitHub — grab the APK from the releases page instead.';
    }
  }

  fetch('latest.json', { cache: 'no-store' })
    .then(function (res) {
      if (!res.ok) throw new Error('no manifest');
      return res.json();
    })
    .then(applyManifest)
    .catch(function () {
      fetch(API, { headers: { Accept: 'application/vnd.github+json' } })
        .then(function (res) {
          if (!res.ok) throw new Error('HTTP ' + res.status);
          return res.json();
        })
        .then(applyRelease)
        .catch(fail);
    });
})();
