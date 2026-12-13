// dashboard-shell.js
// Para to sa shared dashboard shell guys. Ina-adjust nito ang taas ng topbar
// para hindi ma-overlap ang sticky header sa ibang dashboard section.

(() => {
  const topbar = document.querySelector('.topbar');
  if (!topbar) return;

  // Sukatin ang aktwal na taas ng topbar, tapos i-save bilang CSS variable.
  const updateOffset = () => {
    document.documentElement.style.setProperty(
      '--dashboard-topbar-height',
      `${topbar.getBoundingClientRect().height}px`
    );
  };

  // Initial calculation at auto-update kapag nag-resize ang topbar.
  updateOffset();
  if (typeof ResizeObserver !== 'undefined') {
    new ResizeObserver(updateOffset).observe(topbar);
  }
})();