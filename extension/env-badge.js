/**
 * Render the cloud environment badge shared by popup and welcome page.
 * The label is anchored to the resolved cloud baseUrl; /health.env is only
 * evidence used to confirm it or to flag a mismatch. Local mode shows nothing.
 */
(function (global) {
  'use strict';

  function renderEnvironmentBadge(el, cfg, serverEnv) {
    if (!el) return;
    if (!cfg || cfg.mode !== 'cloud') {
      el.hidden = true;
      el.textContent = '';
      el.className = 'env-badge';
      el.removeAttribute('title');
      return;
    }

    const kind = classifyCloudEnvironment(cfg.baseUrl, serverEnv);
    let text;
    let title = '';
    if (kind === 'production') {
      text = t('envProduction');
    } else if (kind === 'staging') {
      text = t('envStaging');
    } else if (kind === 'custom') {
      text = t('envCustom');
    } else if (kind === 'mismatch') {
      text = t('envMismatch');
      const addressKind = classifyCloudEnvironment(cfg.baseUrl, undefined);
      const addressLabel = addressKind === 'staging' ? t('envStaging') : t('envProduction');
      const serverLabel = serverEnv === 'staging' ? t('envStaging') : t('envProduction');
      title = t('envMismatchHint', [addressLabel, serverLabel]);
    } else {
      text = t('envUnknown');
    }

    el.className = 'env-badge env-badge--' + kind;
    el.textContent = text;
    el.hidden = false;
    if (title) el.title = title;
    else el.removeAttribute('title');
  }

  global.renderEnvironmentBadge = renderEnvironmentBadge;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = { renderEnvironmentBadge };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
