// js/status-badges.js
// Ito yung auto badge magic. Huhulihin nito ang status text sa table,
// tapos lalagyan ng kulay kaya hindi na kailangang manual mag-badge sa HTML.
// Ilagay lang AFTER staff.js:
// <script src="../js/status-badges.js"></script>
(function () {
  var TONES = {
    'delivered': 'ok', 'paid': 'ok', 'resolved': 'ok',
    'in transit': 'info', 'out for delivery': 'info', 'at warehouse': 'info',
    'created': 'warn', 'picked up': 'warn', 'pending': 'warn', 'open': 'warn',
    'failed delivery': 'bad', 'lost': 'bad', 'suspicious': 'bad', 'refunded': 'bad'
  };

  function norm(t) { return t.trim().toLowerCase().replace(/[_-]+/g, ' ').replace(/\s+/g, ' '); }

  // Paikot sa mga table cell; pag kilalang status, gawing colored badge.
  function decorate(root) {
    root.querySelectorAll('td').forEach(function (td) {
      if (td.querySelector('.badge') || td.children.length) return;
      var text = td.textContent;
      var tone = TONES[norm(text)];
      if (!tone) return;
      var span = document.createElement('span');
      span.className = 'badge badge-' + tone;
      span.textContent = text.trim();
      td.textContent = '';
      td.appendChild(span);
    });
  }

  // Mga table na gusto nating lagyan ng badge at bantayan kung may bagong row.
  ['shipmentRows', 'paymentRows', 'caseRows'].forEach(function (id) {
    var body = document.getElementById(id);
    if (!body) return;
    decorate(body);
    new MutationObserver(function () { decorate(body); }).observe(body, { childList: true });
  });
})();
