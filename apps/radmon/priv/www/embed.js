/* Radiation Monitor embed loader.
 *   <div data-radmon data-lat="44" data-lng="20" data-zoom="5"
 *        data-layers="stations,wind,points" data-point="<id>" style="height:480px"></div>
 *   <script src="https://<host>/embed.js" async></script>
 * Works in any page (TechUpgrade tenant, WordPress, Averato messenger webviews). */
(function () {
  var me = document.currentScript || document.querySelector('script[src$="embed.js"]');
  // the directory the loader came from: the site root, or a prefix such as /radiation/
  var base = new URL('.', me.src).href.replace(/\/$/, '');
  document.querySelectorAll('[data-radmon]:not([data-radmon-ready])').forEach(function (el) {
    var q = new URLSearchParams();
    ['lat', 'lng', 'zoom', 'layers', 'point', 'theme'].forEach(function (k) {
      if (el.dataset[k]) q.set(k, el.dataset[k]);
    });
    var f = document.createElement('iframe');
    f.src = base + '/embed.html?' + q.toString();
    f.title = 'Radiation monitor map';
    f.loading = 'lazy';
    f.allow = 'fullscreen';
    f.allowFullscreen = true;
    f.style.cssText = 'border:0;width:100%;height:100%;min-height:320px;display:block';
    el.appendChild(f);
    el.setAttribute('data-radmon-ready', '');
  });
})();
