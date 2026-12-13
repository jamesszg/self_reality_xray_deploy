/* LinNote 小站 — progressive enhancement only; every page works without this file. */
(function () {
  'use strict';

  var root = document.documentElement;

  function readStoredTheme() {
    try {
      return localStorage.getItem('theme');
    } catch (e) {
      return null;
    }
  }

  function storeTheme(theme) {
    try {
      localStorage.setItem('theme', theme);
    } catch (e) {
      /* storage is blocked: the choice simply will not persist */
    }
  }

  /* ---- light / dark toggle ---- */
  var toggle = document.querySelector('.theme-toggle');
  if (toggle) {
    toggle.addEventListener('click', function () {
      var next = root.dataset.theme === 'dark' ? 'light' : 'dark';
      root.dataset.theme = next;
      storeTheme(next);
    });
  }

  /* ---- live filtering of the navigation cards ---- */
  var input = document.getElementById('site-search');
  if (!input) return;

  var search = input.closest('.search');
  var cards = Array.prototype.slice.call(document.querySelectorAll('.card'));
  var categories = Array.prototype.slice.call(document.querySelectorAll('.category'));
  var empty = document.getElementById('search-empty');
  var count = document.getElementById('search-count');
  var total = cards.length;

  function applyFilter() {
    var query = input.value.trim().toLowerCase();
    var shown = 0;

    cards.forEach(function (card) {
      var hit = !query || card.textContent.toLowerCase().indexOf(query) !== -1;
      card.hidden = !hit;
      if (hit) shown += 1;
    });
    categories.forEach(function (category) {
      category.hidden = !category.querySelector('.card:not([hidden])');
    });

    if (empty) empty.hidden = shown !== 0;
    if (count) count.textContent = query ? shown + ' / ' + total + ' 个站点' : '';
    if (search) search.classList.toggle('filled', input.value !== '');
  }

  input.addEventListener('input', applyFilter);

  document.addEventListener('keydown', function (event) {
    var active = document.activeElement;
    var tag = (active && active.tagName) || '';
    var typing = tag === 'INPUT' || tag === 'TEXTAREA';

    if (event.key === '/' && !typing) {
      event.preventDefault();
      input.focus();
    } else if (event.key === 'Escape' && active === input) {
      input.value = '';
      applyFilter();
      input.blur();
    }
  });

  /* ---- highlight the section currently in view ---- */
  var navLinks = Array.prototype.slice.call(document.querySelectorAll('.site-nav a[href^="#"]'));
  if (navLinks.length && 'IntersectionObserver' in window) {
    var byId = {};
    navLinks.forEach(function (link) {
      byId[link.getAttribute('href').slice(1)] = link;
    });

    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (!entry.isIntersecting) return;
        navLinks.forEach(function (link) {
          link.classList.remove('active');
        });
        if (byId[entry.target.id]) byId[entry.target.id].classList.add('active');
      });
    }, { rootMargin: '-40% 0px -55% 0px' });

    Object.keys(byId).forEach(function (id) {
      var target = document.getElementById(id);
      if (target) observer.observe(target);
    });
  }
})();
