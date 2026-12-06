// dashboard-shell.js

(() => {
  const topbar = document.querySelector('.topbar');
  if (!topbar) return;

  const updateOffset = () => {
    document.documentElement.style.setProperty(
      '--dashboard-topbar-height',
      `${topbar.getBoundingClientRect().height}px`
    );
  };

  updateOffset();
  if (typeof ResizeObserver !== 'undefined') {
    new ResizeObserver(updateOffset).observe(topbar);
  }
})();