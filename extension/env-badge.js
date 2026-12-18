/**
 * Render the cloud environment badge shared by popup and welcome page.
 * The label is anchored to the resolved cloud baseUrl; /health.env is only
 * evidence used to confirm it or to flag a mismatch. Local mode and the
 * official production environment both show nothing: production is the
 * default, so only deviations (staging/custom/unknown/mismatch) get a badge.
 */
(function (global) {
  'use strict';

  function syncWelcomeWrapper(el) {
    const wrap = el.parentElement;
    if (wrap && wrap.classList && wrap.classList.contains('welcome-env')) {
      wrap.hidden = el.hidden;
    }
  }

  function hideBadge(el) {
    el.hidden = true;
    el.textContent = '';
    el.className = 'env-badge';
    el.removeAttribute('title');
    syncWelcomeWrapper(el);
  }

  function renderEnvironmentBadge(el, cfg, serverEnv) {
    if (!el) return;
    if (!cfg || cfg.mode !== 'cloud') {
      hideBadge(el);
      return;
    }

    const kind = classifyCloudEnvironment(cfg.baseUrl, serverEnv);
    // Official production is the quiet default — no "Production" badge.
    if (kind === 'production') {
      hideBadge(el);
      return;
    }

    let text;
    let title = '';
    if (kind === 'staging') {
      text = t('envStaging');
      title = t('envStagingHint');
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
    syncWelcomeWrapper(el);
  }

  global.renderEnvironmentBadge = renderEnvironmentBadge;
  if (typeof module !== 'undefined' && module.exports) {
    module.exports = { renderEnvironmentBadge };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
