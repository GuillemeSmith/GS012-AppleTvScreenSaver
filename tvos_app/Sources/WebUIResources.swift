import Foundation

enum WebUIResources {
    static func oauthCallbackHTML(code: String?, error: String?) -> String {
        if let error, !error.isEmpty {
            let escaped = escapeHTML(error)
            return """
            <!doctype html><html lang="fr"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Autorisation annulée</title></head>
            <body style="font-family:system-ui,sans-serif;max-width:560px;margin:2rem auto;padding:1.5rem;background:#0b1120;color:#f8fafc">
              <h2>Autorisation annulée</h2>
              <p>\(escaped)</p>
            </body></html>
            """
        }
        let escapedCode = escapeHTML(code ?? "")
        return """
        <!doctype html><html lang="fr"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Code Google Drive</title></head>
        <body style="font-family:system-ui,sans-serif;max-width:560px;margin:2rem auto;padding:1.5rem;background:#0b1120;color:#f8fafc">
          <h2>Code d'autorisation Google prêt</h2>
          <p>Copiez ce code et collez-le dans la page <strong>Apple TV Souvenirs</strong> :</p>
          <textarea readonly onclick="this.select()" style="width:100%;height:90px;font-size:14px;padding:10px;border-radius:8px;background:#0f172a;color:#f8fafc;border:1px solid #334155">\(escapedCode)</textarea>
        </body></html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static let indexHTML: String = #"""
<!doctype html>
<html lang="fr">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
  <title>Apple TV Souvenirs — Accès Sécurisé</title>
  <style>
    :root {
      --bg: #070b14;
      --card: #111827;
      --card-2: #172033;
      --border: rgba(255, 255, 255, 0.1);
      --text: #f8fafc;
      --muted: #94a3b8;
      --accent: #3b82f6;
      --accent-hover: #2563eb;
      --ok: #10b981;
      --warn: #f59e0b;
      --danger: #ef4444;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: radial-gradient(circle at top right, #172554 0%, var(--bg) 55%);
      color: var(--text);
      min-height: 100vh;
    }
    a { color: #60a5fa; }
    .topbar {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 16px 20px;
      background: rgba(15, 23, 42, 0.85);
      backdrop-filter: blur(12px);
      border-bottom: 1px solid var(--border);
      position: sticky;
      top: 0;
      z-index: 20;
    }
    .brand { display: flex; align-items: center; gap: 12px; }
    .brand-icon { font-size: 1.8rem; }
    .brand h1 { margin: 0; font-size: 1.15rem; }
    .subtitle { margin: 2px 0 0; font-size: 0.8rem; color: var(--muted); }
    .topbar-actions { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
    .container { max-width: 1120px; margin: 0 auto; padding: 20px 16px 48px; }
    .auth-shell { max-width: 520px; margin: 28px auto; }
    .card {
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 16px;
      padding: 18px;
      box-shadow: 0 10px 30px rgba(0,0,0,0.35);
      margin-bottom: 18px;
    }
    .pill {
      display: inline-flex; align-items: center; gap: 6px;
      padding: 6px 12px; border-radius: 999px; font-size: 0.82rem; font-weight: 600;
      background: var(--card-2); border: 1px solid var(--border);
    }
    .pill.ok { background: rgba(16,185,129,0.16); border-color: rgba(16,185,129,0.4); color: #6ee7b7; }
    .pill.warn { background: rgba(245,158,11,0.16); border-color: rgba(245,158,11,0.4); color: #fcd34d; }
    .btn {
      border: 1px solid var(--border); background: var(--card-2); color: var(--text);
      padding: 9px 14px; border-radius: 10px; font-size: 0.9rem; font-weight: 600;
      cursor: pointer; text-decoration: none; display: inline-flex; align-items: center; gap: 6px;
    }
    .btn:hover { background: #1e293b; }
    .btn-primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    .btn-primary:hover { background: var(--accent-hover); }
    .btn-danger { background: rgba(239,68,68,0.18); border-color: rgba(239,68,68,0.4); color: #fca5a5; }
    .btn-small { padding: 6px 10px; font-size: 0.82rem; border-radius: 8px; }
    .btn-large { padding: 11px 18px; font-size: 0.95rem; }
    .hidden { display: none !important; }
    .hint { color: var(--muted); font-size: 0.84rem; line-height: 1.45; }
    .error-text { color: #fca5a5; font-size: 0.88rem; margin: 8px 0 0; }
    .grid-2 { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; }
    @media (max-width: 720px) { .grid-2 { grid-template-columns: 1fr; } }
    .field { display: flex; flex-direction: column; gap: 6px; margin-bottom: 12px; }
    .field span { font-size: 0.85rem; color: #cbd5e1; font-weight: 600; }
    input[type="text"], input[type="password"], input[type="number"], select {
      width: 100%; padding: 10px 12px; border-radius: 10px; border: 1px solid var(--border);
      background: #0b1220; color: var(--text); font-size: 0.95rem;
    }
    .checkbox-row { display: flex; align-items: center; gap: 10px; margin: 8px 0; cursor: pointer; font-size: 0.92rem; }
    .checkbox-row input { width: 18px; height: 18px; accent-color: var(--accent); }
    .row-wrap { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; }
    .upload-card {
      border: 2px dashed rgba(96,165,250,0.4); text-align: center; padding: 26px 18px;
      background: linear-gradient(180deg, rgba(30,58,138,0.15) 0%, var(--card) 100%);
    }
    .upload-card.dragover { border-color: #60a5fa; background: rgba(59,130,246,0.16); }
    .progress-track { height: 10px; border-radius: 999px; background: #0f172a; overflow: hidden; margin: 10px 0; }
    .progress-fill { height: 100%; width: 0%; background: var(--accent); transition: width 0.15s ease; }
    .upload-file-row { display: flex; justify-content: space-between; font-size: 0.85rem; padding: 6px 0; border-bottom: 1px solid rgba(255,255,255,0.06); gap: 8px; }
    .upload-file-row.done { color: #6ee7b7; }
    .upload-file-row.error { color: #fca5a5; }
    .gallery-toolbar { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 10px; margin-bottom: 14px; }
    .filter-tabs { display: flex; gap: 6px; }
    .tab {
      background: var(--card); color: var(--muted); border: 1px solid var(--border);
      padding: 7px 14px; border-radius: 999px; cursor: pointer; font-weight: 600;
    }
    .tab.active { background: var(--accent); border-color: var(--accent); color: #fff; }
    .gallery-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(165px, 1fr)); gap: 12px; }
    .media-card {
      background: var(--card); border: 1px solid var(--border); border-radius: 12px; overflow: hidden;
      cursor: pointer; transition: transform 0.12s ease;
    }
    .media-card:hover { transform: translateY(-2px); }
    .media-thumb-wrap { position: relative; aspect-ratio: 1 / 1; background: #0b1220; overflow: hidden; }
    .media-thumb-wrap img { width: 100%; height: 100%; object-fit: cover; display: block; }
    .video-placeholder { width: 100%; height: 100%; display: flex; align-items: center; justify-content: center; font-size: 2.2rem; }
    .media-badge {
      position: absolute; left: 8px; top: 8px; background: rgba(15,23,42,0.8);
      padding: 3px 8px; border-radius: 999px; font-size: 0.72rem; font-weight: 700;
    }
    .media-delete {
      position: absolute; right: 8px; top: 8px; background: rgba(15,23,42,0.82); border: 1px solid var(--border);
      color: #fff; border-radius: 8px; padding: 4px 7px; cursor: pointer; font-size: 0.85rem;
    }
    .media-info { padding: 8px 10px; display: flex; justify-content: space-between; gap: 6px; font-size: 0.78rem; }
    .media-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .media-size { color: var(--muted); white-space: nowrap; }
    .auth-flow-box {
      margin-top: 14px; padding: 14px; border-radius: 12px; background: #0b1220; border: 1px solid rgba(96,165,250,0.35);
    }
    details.mini-guide { margin: 10px 0 14px; background: #0b1220; border: 1px solid var(--border); border-radius: 10px; padding: 10px 14px; }
    details.mini-guide summary { cursor: pointer; font-weight: 600; font-size: 0.9rem; }
    details.mini-guide ol { padding-left: 18px; margin: 10px 0 4px; color: #cbd5e1; font-size: 0.86rem; line-height: 1.5; }
    .modal {
      position: fixed; inset: 0; background: rgba(2,6,23,0.78); backdrop-filter: blur(6px);
      display: flex; align-items: center; justify-content: center; padding: 16px; z-index: 40;
    }
    .modal-card {
      width: 100%; max-width: 720px; max-height: 92vh; overflow-y: auto;
      background: var(--card); border: 1px solid var(--border); border-radius: 18px; padding: 20px;
    }
    .modal-header { display: flex; align-items: center; justify-content: space-between; margin-bottom: 14px; }
    .modal-header h3 { margin: 0; }
    .modal-close { background: transparent; border: none; color: var(--muted); font-size: 1.2rem; cursor: pointer; }
    .modal-footer { display: flex; justify-content: flex-end; align-items: center; gap: 10px; margin-top: 18px; }
    .lightbox-inner { position: relative; max-width: 94vw; max-height: 92vh; display: flex; flex-direction: column; align-items: center; gap: 10px; }
    .lightbox-content img, .lightbox-content video { max-width: 92vw; max-height: 82vh; border-radius: 12px; }
    .lightbox-close { align-self: flex-end; background: rgba(15,23,42,0.9); color: #fff; border: 1px solid var(--border); border-radius: 999px; width: 36px; height: 36px; cursor: pointer; }
    .empty-state { text-align: center; color: var(--muted); padding: 36px 16px; }
    code { background: rgba(15,23,42,0.9); padding: 2px 6px; border-radius: 6px; font-size: 0.85em; }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="brand">
      <span class="brand-icon" aria-hidden="true">📺</span>
      <div>
        <h1>Apple TV Souvenirs</h1>
        <p class="subtitle">100 % autonome sur Apple TV • Accès Maître sécurisé</p>
      </div>
    </div>
    <div class="topbar-actions">
      <span id="storage-pill" class="pill">🔒 Protégé</span>
      <button id="lock-btn" class="btn hidden" type="button">🔒 Verrouiller</button>
      <button id="settings-btn" class="btn hidden" type="button">⚙️ Réglages</button>
    </div>
  </header>

  <main class="container">
    <!-- 1. Activation initiale Maître (code affiché sur la TV) -->
    <section id="master-setup-view" class="auth-shell hidden">
      <div class="card">
        <h2 style="margin-top:0">🔐 Activation de l'accès Maître</h2>
        <p class="hint">Pour protéger vos clés Google Drive, vos photos et vos réglages contre les autres utilisateurs du Wi-Fi, définissez un mot de passe Maître à l'aide du code à 6 chiffres affiché sur l'écran de votre Apple TV.</p>
        <form id="master-setup-form">
          <label class="field">
            <span>Code à 6 chiffres affiché sur l'Apple TV</span>
            <input id="setup-code-input" type="text" inputmode="numeric" autocomplete="one-time-code" placeholder="123456" required>
          </label>
          <label class="field">
            <span>Nouveau mot de passe Maître (6 caractères min.)</span>
            <input id="setup-pin-input" type="password" autocomplete="new-password" placeholder="••••••" required>
          </label>
          <label class="field">
            <span>Confirmer le mot de passe Maître</span>
            <input id="setup-pin-confirm" type="password" autocomplete="new-password" placeholder="••••••" required>
          </label>
          <p id="setup-error" class="error-text hidden"></p>
          <div style="margin-top:16px">
            <button class="btn btn-primary btn-large" style="width:100%;justify-content:center" type="submit">Activer l'accès Maître</button>
          </div>
        </form>
      </div>
    </section>

    <!-- 2. Écran verrouillé (Master login + optionnellement dépôt invité aveugle) -->
    <section id="locked-view" class="auth-shell hidden">
      <div class="card">
        <h2 style="margin-top:0">🔒 Accès Maître requis</h2>
        <p class="hint">Seul le Maître peut consulter la galerie, les réglages ou les identifiants Google Drive.</p>
        <form id="login-form">
          <label class="field">
            <span>Mot de passe Maître</span>
            <input id="login-pin-input" type="password" autocomplete="current-password" placeholder="••••••" required>
          </label>
          <p id="login-error" class="error-text hidden"></p>
          <div style="margin-top:16px">
            <button class="btn btn-primary btn-large" style="width:100%;justify-content:center" type="submit">Déverrouiller</button>
          </div>
        </form>
      </div>

      <div id="guest-upload-card" class="card upload-card hidden">
        <input id="guest-file-input" type="file" multiple accept="image/*,video/*,.heic,.heif,.hif,.mov,.mp4,.m4v,.mkv,.avi,.webp,.3gp,.mts,.m2ts,.mpg,.mpeg,.ogv" hidden>
        <div style="font-size:1.8rem; margin-bottom:6px">📤</div>
        <h3 style="margin:0 0 6px">Dépôt invité (envoi uniquement)</h3>
        <p class="hint" style="margin:0 0 14px">Envoyez vos photos ou vidéos vers l'Apple TV sans voir la galerie ni les réglages.</p>
        <button id="guest-pick-btn" class="btn btn-primary" type="button">Envoyer des photos / vidéos</button>
        <div id="guest-progress-panel" class="hidden" style="text-align:left;margin-top:16px">
          <div class="row-wrap" style="justify-content:space-between">
            <strong id="guest-overall-title">Envoi...</strong>
            <span id="guest-overall-pct">0%</span>
          </div>
          <div class="progress-track"><div id="guest-overall-bar" class="progress-fill"></div></div>
          <div id="guest-file-list"></div>
        </div>
      </div>
    </section>

    <!-- 3. Espace complet réservé au Maître -->
    <div id="master-app-view" class="hidden">
      <section id="gdrive-card" class="card">
        <div class="row-wrap" style="justify-content:space-between; margin-bottom:10px">
          <h2 style="margin:0; font-size:1.15rem">☁️ Connexion Google Drive</h2>
          <div class="row-wrap">
            <span id="gdrive-status-badge" class="pill">Non connecté</span>
            <a id="gd-open-folder-link" class="btn btn-small hidden" href="#" target="_blank" rel="noopener">📂 Ouvrir Drive</a>
            <button id="gdrive-disconnect-btn" class="btn btn-danger btn-small hidden" type="button">Déconnecter</button>
          </div>
        </div>

        <div id="gdrive-setup-fields">
          <details class="mini-guide" open>
            <summary>Comment connecter votre Google Drive (gratuit, 3 min, sans Raspberry Pi)</summary>
            <ol>
              <li>Ouvrez <a href="https://console.cloud.google.com/" target="_blank" rel="noopener">Google Cloud Console</a> et créez un projet gratuit.</li>
              <li>Dans <em>API et services → Bibliothèque</em>, activez <strong>Google Drive API</strong>.</li>
              <li>Dans <em>Écran de consentement OAuth</em>, choisissez <strong>Externe</strong> puis ajoutez votre e-mail dans <em>Utilisateurs tests</em>.</li>
              <li>Dans <em>Identifiants → Créer → ID client OAuth</em>, sélectionnez <strong>Application de bureau</strong>.</li>
              <li>Collez le <strong>Client ID</strong> et le <strong>Client Secret</strong> ci-dessous puis cliquez sur <strong>Connecter Google Drive</strong>.</li>
            </ol>
          </details>

          <div class="grid-2">
            <label class="field">
              <span>Client ID Google</span>
              <input id="gd-client-id" type="text" placeholder="123456789-xxxx.apps.googleusercontent.com">
            </label>
            <label class="field">
              <span>Client Secret Google</span>
              <input id="gd-client-secret" type="password" placeholder="GOCSPX-...">
            </label>
          </div>
          <label class="field">
            <span>Nom du dossier ou URL Google Drive</span>
            <input id="gd-folder-name" type="text" value="AppleTV-Souvenirs" placeholder="AppleTV-Souvenirs ou https://drive.google.com/drive/folders/...">
          </label>
          <div class="row-wrap">
            <button id="gdrive-connect-btn" class="btn btn-primary" type="button">Connecter Google Drive</button>
            <button id="save-folder-btn" class="btn hidden" type="button">Changer de dossier</button>
          </div>

          <div id="gd-code-box" class="auth-flow-box hidden">
            <p style="margin-top:0">1. Ouvrez le lien d'autorisation Google ci-dessous et acceptez l'accès :</p>
            <p><a id="gd-auth-link" class="btn btn-primary btn-small" href="#" target="_blank" rel="noopener">Ouvrir la page Google</a></p>
            <p class="hint">Après validation, le navigateur affichera une adresse commençant par <code>http://localhost:...</code> (même si la page indique « Site inaccessible », c'est normal !). Copiez toute l'URL de la barre d'adresse et collez-la ici :</p>
            <label class="field">
              <span>2. Collez l'URL complète (ou le code) :</span>
              <input id="gd-auth-code-input" type="text" placeholder="http://localhost:8090/api/gdrive/callback?code=...">
            </label>
            <button id="gd-exchange-btn" class="btn btn-primary btn-small" type="button">Valider le code</button>
          </div>
          <p id="gdrive-error" class="error-text hidden"></p>
        </div>
      </section>

      <section id="drop-zone" class="card upload-card">
        <input id="file-input" type="file" multiple accept="image/*,video/*,.heic,.heif,.hif,.mov,.mp4,.m4v,.mkv,.avi,.webp,.3gp,.mts,.m2ts,.mpg,.mpeg,.ogv" hidden>
        <div style="font-size:2rem; margin-bottom:6px">☁️</div>
        <h2 style="margin:0 0 6px; font-size:1.15rem">Ajouter des photos &amp; vidéos</h2>
        <p class="hint" style="margin:0 0 14px">Envoyez depuis votre téléphone directement vers votre Google Drive et le diaporama Apple TV.</p>
        <div class="row-wrap" style="justify-content:center">
          <button id="pick-files-btn" class="btn btn-primary btn-large" type="button">Choisir des fichiers</button>
          <a id="open-drive-btn" class="btn btn-large hidden" href="#" target="_blank" rel="noopener">📂 Ouvrir Google Drive</a>
        </div>
      </section>

      <section id="upload-progress-panel" class="card hidden">
        <div class="row-wrap" style="justify-content:space-between">
          <strong id="upload-overall-title">Envoi en cours...</strong>
          <span id="upload-overall-pct">0%</span>
        </div>
        <div class="progress-track">
          <div id="upload-overall-bar" class="progress-fill"></div>
        </div>
        <div id="upload-file-list"></div>
      </section>

      <section>
        <div class="gallery-toolbar">
          <div class="filter-tabs" role="tablist">
            <button class="tab active" data-filter="all" type="button">Tous</button>
            <button class="tab" data-filter="image" type="button">Photos</button>
            <button class="tab" data-filter="video" type="button">Vidéos</button>
          </div>
          <div class="row-wrap">
            <span id="gallery-stats" class="hint">0 fichier</span>
            <button id="refresh-btn" class="btn btn-small" type="button">↻ Actualiser</button>
          </div>
        </div>
        <div id="gallery-grid" class="gallery-grid"></div>
        <div id="empty-state" class="empty-state hidden"></div>
      </section>
    </div>
  </main>

  <!-- Modal Réglages (Maître uniquement) -->
  <div id="settings-modal" class="modal hidden" role="dialog" aria-modal="true">
    <div class="modal-card">
      <div class="modal-header">
        <h3>Réglages du diaporama &amp; Sécurité Maître</h3>
        <button class="modal-close" data-close="settings-modal" type="button">✕</button>
      </div>
      <div>
        <label class="field">
          <span>Disposition de l'écran</span>
          <select id="ss-layout">
            <option value="mosaic">Mosaïque animée (Photos + Vidéos)</option>
            <option value="single">Un seul média plein écran</option>
          </select>
        </label>
        <div class="grid-2">
          <label class="field">
            <span>Durée des photos (secondes)</span>
            <input id="ss-duration" type="number" min="2" max="120" value="8">
          </label>
          <div>
            <label class="checkbox-row"><input id="ss-shuffle" type="checkbox" checked> <span>Ordre aléatoire</span></label>
            <label class="checkbox-row"><input id="ss-mute" type="checkbox"> <span>Couper le son des vidéos</span></label>
            <label class="checkbox-row"><input id="ss-clock" type="checkbox" checked> <span>Afficher l'heure</span></label>
          </div>
        </div>
        <hr style="border:none;border-top:1px solid var(--border);margin:14px 0">
        <label class="field">
          <span>Dossier Google Drive (nom ou URL)</span>
          <input id="ss-folder-name" type="text" placeholder="AppleTV-Souvenirs">
        </label>
        <hr style="border:none;border-top:1px solid var(--border);margin:14px 0">
        <h4 style="margin:0 0 8px">Sécurité Maître</h4>
        <label class="checkbox-row">
          <input id="allow-guest-upload" type="checkbox">
          <span>Autoriser l'envoi invité (dépôt uniquement, sans accès galerie/réglages)</span>
        </label>
        <div class="grid-2" style="margin-top:10px">
          <label class="field">
            <span>Mot de passe Maître actuel</span>
            <input id="pin-current" type="password" autocomplete="current-password" placeholder="••••••">
          </label>
          <label class="field">
            <span>Nouveau mot de passe (6-64 car.)</span>
            <input id="pin-new" type="password" autocomplete="new-password" placeholder="••••••">
          </label>
        </div>
        <div class="row-wrap">
          <button id="change-pin-btn" class="btn btn-small" type="button">Changer le mot de passe</button>
          <button id="revoke-sessions-btn" class="btn btn-danger btn-small" type="button">Déconnecter les autres appareils</button>
          <span id="pin-change-msg" class="hint"></span>
        </div>
      </div>
      <div class="modal-footer">
        <span id="settings-msg" class="hint"></span>
        <button class="btn" data-close="settings-modal" type="button">Fermer</button>
        <button id="save-settings-btn" class="btn btn-primary" type="button">Enregistrer</button>
      </div>
    </div>
  </div>

  <!-- Lightbox (Maître uniquement) -->
  <div id="lightbox" class="modal hidden" role="dialog" aria-modal="true">
    <div class="lightbox-inner">
      <button id="lightbox-close" class="lightbox-close" type="button">✕</button>
      <div id="lightbox-content" class="lightbox-content"></div>
      <div id="lightbox-caption" class="hint"></div>
    </div>
  </div>

  <script>
  (() => {
    const state = { status: null, items: [], lastSig: null, filter: "all" };
    const $ = (id) => document.getElementById(id);

    function sig(list) {
      return (list || []).map((i) => `${i.id}:${i.size || 0}:${i.mtime || 0}:${i.name || ""}`).join("|");
    }

    function isHeic(item) {
      const m = (item && item.mime_type ? item.mime_type : "").toLowerCase();
      const n = item && item.name ? item.name : "";
      return m === "image/heic" || m === "image/heif" || /\.(heic|heif|hif)$/i.test(n);
    }

    function fmtBytes(bytes) {
      if (!bytes || bytes <= 0) return "0 o";
      const units = ["o", "Ko", "Mo", "Go", "To"];
      let idx = 0, val = bytes;
      while (val >= 1024 && idx < units.length - 1) { val /= 1024; idx++; }
      return `${val < 10 && idx > 0 ? val.toFixed(1) : Math.round(val)} ${units[idx]}`;
    }

    async function apiJson(url, opts = {}) {
      const res = await fetch(url, { credentials: "same-origin", ...opts });
      const text = await res.text();
      let data = {};
      try { data = text ? JSON.parse(text) : {}; } catch { data = { error: text || "Réponse invalide" }; }
      if (!res.ok) {
        if (res.status === 401 && state.status && state.status.authenticated) {
          state.status.authenticated = false;
          renderAuthShell();
        }
        const err = new Error(data.error || `Erreur HTTP ${res.status}`);
        err.status = res.status;
        throw err;
      }
      return data;
    }

    function openModal(id) { $(id).classList.remove("hidden"); }
    function closeModal(id) { $(id).classList.add("hidden"); }

    function renderAuthShell() {
      const st = state.status || { master_configured: false, authenticated: false };
      const setupView = $("master-setup-view");
      const lockedView = $("locked-view");
      const masterView = $("master-app-view");
      const lockBtn = $("lock-btn");
      const settingsBtn = $("settings-btn");
      const pill = $("storage-pill");

      setupView.classList.add("hidden");
      lockedView.classList.add("hidden");
      masterView.classList.add("hidden");
      lockBtn.classList.add("hidden");
      settingsBtn.classList.add("hidden");
      pill.classList.remove("ok", "warn");

      if (!st.master_configured) {
        setupView.classList.remove("hidden");
        pill.textContent = "🔐 Activation requise";
        pill.classList.add("warn");
        return;
      }

      if (!st.authenticated) {
        lockedView.classList.remove("hidden");
        $("guest-upload-card").classList.toggle("hidden", !(st.allow_guest_upload && st.gdrive_connected));
        pill.textContent = "🔒 Verrouillé";
        return;
      }

      masterView.classList.remove("hidden");
      lockBtn.classList.remove("hidden");
      settingsBtn.classList.remove("hidden");
      updateDriveBadge(st);
    }

    function updateDriveBadge(st) {
      const badge = $("gdrive-status-badge");
      const pill = $("storage-pill");
      const disBtn = $("gdrive-disconnect-btn");
      const openLink = $("gd-open-folder-link");
      const openBtn = $("open-drive-btn");
      const saveFolderBtn = $("save-folder-btn");
      const guide = document.querySelector("#gdrive-setup-fields details.mini-guide");

      badge.classList.remove("ok", "warn");
      pill.classList.remove("ok", "warn");

      const folderLabel = st.gdrive_folder_name || "AppleTV-Souvenirs";
      const folderUrl = st.gdrive_folder_url || "";

      if (st.gdrive_connected) {
        pill.textContent = `☁️ ${folderLabel}`;
        pill.classList.add("ok");
        badge.textContent = `✓ Connecté (${folderLabel})`;
        badge.classList.add("ok");
        disBtn.classList.remove("hidden");
        saveFolderBtn.classList.remove("hidden");
        if (guide) guide.open = false;
        if (folderUrl) {
          openLink.href = folderUrl; openLink.classList.remove("hidden");
          openBtn.href = folderUrl; openBtn.classList.remove("hidden");
        } else {
          openLink.classList.add("hidden"); openBtn.classList.add("hidden");
        }
      } else {
        pill.textContent = "⚠️ Drive : Non connecté";
        pill.classList.add("warn");
        badge.textContent = "Non connecté";
        disBtn.classList.add("hidden");
        saveFolderBtn.classList.add("hidden");
        openLink.classList.add("hidden");
        openBtn.classList.add("hidden");
        if (guide) guide.open = true;
      }
    }

    async function loadStatus() {
      const st = await apiJson("/api/status");
      state.status = st;
      renderAuthShell();
      if (!st.authenticated) return;

      if (st.gdrive_client_id && !$("gd-client-id").value) {
        $("gd-client-id").value = st.gdrive_client_id;
      }
      if (st.gdrive_has_client_secret) {
        $("gd-client-secret").placeholder = "•••••••• (déjà enregistré)";
      }
      if (st.gdrive_folder_name) {
        $("gd-folder-name").value = st.gdrive_folder_name;
      }
    }

    async function loadMedia(forceRefresh = false) {
      if (!state.status || !state.status.authenticated) return;
      try {
        const data = await apiJson(forceRefresh ? "/api/media?refresh=1" : "/api/media");
        const nextItems = data.items || [];
        const s = sig(nextItems);
        if (s !== state.lastSig || forceRefresh) {
          state.items = nextItems;
          state.lastSig = s;
          renderGallery();
        }
      } catch (err) {
        console.error(err);
      }
    }

    function renderGallery() {
      const grid = $("gallery-grid");
      const empty = $("empty-state");
      const filtered = state.items.filter((i) => state.filter === "all" || i.kind === state.filter);
      const totalSize = filtered.reduce((acc, i) => acc + (i.size || 0), 0);
      $("gallery-stats").textContent = `${filtered.length} fichier${filtered.length > 1 ? "s" : ""} • ${fmtBytes(totalSize)}`;

      if (!filtered.length) {
        grid.innerHTML = "";
        empty.classList.remove("hidden");
        if (state.status && !state.status.gdrive_connected) {
          empty.innerHTML = "<p>Connectez Google Drive ci-dessus pour afficher et synchroniser vos souvenirs.</p>";
        } else {
          empty.innerHTML = "<p>Aucun média dans ce dossier. Ajoutez vos photos ou vidéos ci-dessus !</p>";
        }
        return;
      }

      empty.classList.add("hidden");
      grid.innerHTML = "";
      for (const item of filtered) {
        const card = document.createElement("div");
        card.className = "media-card";
        const wrap = document.createElement("div");
        wrap.className = "media-thumb-wrap";

        const img = document.createElement("img");
        img.loading = "lazy";
        img.alt = item.name;
        img.src = `/api/thumb/${encodeURIComponent(item.id)}?size=480`;
        img.onerror = () => {
          if (item.kind === "video" || isHeic(item)) {
            const ph = document.createElement("div");
            ph.className = "video-placeholder";
            ph.textContent = item.kind === "video" ? "🎬" : "🖼️";
            img.replaceWith(ph);
          } else {
            img.onerror = null;
            img.src = `/media/${encodeURIComponent(item.id)}/${encodeURIComponent(item.name)}`;
          }
        };
        wrap.appendChild(img);

        const badge = document.createElement("span");
        badge.className = "media-badge";
        badge.textContent = item.kind === "video" ? "▶ Vidéo" : "Photo";
        wrap.appendChild(badge);

        const delBtn = document.createElement("button");
        delBtn.className = "media-delete";
        delBtn.type = "button";
        delBtn.textContent = "🗑️";
        delBtn.addEventListener("click", (e) => {
          e.stopPropagation();
          confirmDelete(item);
        });
        wrap.appendChild(delBtn);

        const info = document.createElement("div");
        info.className = "media-info";
        const nameEl = document.createElement("span");
        nameEl.className = "media-name";
        nameEl.textContent = item.name;
        const sizeEl = document.createElement("span");
        sizeEl.className = "media-size";
        sizeEl.textContent = fmtBytes(item.size);
        info.append(nameEl, sizeEl);

        card.append(wrap, info);
        card.addEventListener("click", () => openLightbox(item));
        grid.appendChild(card);
      }
    }

    function openLightbox(item) {
      const container = $("lightbox-content");
      container.innerHTML = "";
      const mediaUrl = `/media/${encodeURIComponent(item.id)}/${encodeURIComponent(item.name)}`;
      if (item.kind === "video") {
        const vid = document.createElement("video");
        vid.src = mediaUrl;
        vid.controls = true;
        vid.autoplay = true;
        vid.playsInline = true;
        container.appendChild(vid);
      } else {
        const img = document.createElement("img");
        img.src = isHeic(item) ? `/api/thumb/${encodeURIComponent(item.id)}?size=2048` : mediaUrl;
        img.alt = item.name;
        container.appendChild(img);
      }
      $("lightbox-caption").textContent = `${item.name} (${fmtBytes(item.size)})`;
      openModal("lightbox");
    }

    function closeLightbox() {
      $("lightbox-content").innerHTML = "";
      closeModal("lightbox");
    }

    async function confirmDelete(item) {
      if (!confirm(`Supprimer « ${item.name} » ?`)) return;
      try {
        await apiJson(`/api/media/${encodeURIComponent(item.id)}`, { method: "DELETE" });
        await loadMedia(true);
      } catch (err) {
        alert(err.message);
      }
    }

    function uploadOne(file, onProgress) {
      return new Promise((resolve, reject) => {
        const xhr = new XMLHttpRequest();
        xhr.open("PUT", `/api/upload?name=${encodeURIComponent(file.name)}`);
        xhr.withCredentials = true;
        xhr.setRequestHeader("Content-Type", file.type || "application/octet-stream");
        xhr.upload.onprogress = (ev) => {
          if (ev.lengthComputable) onProgress(ev.loaded, ev.total);
        };
        xhr.onload = () => {
          if (xhr.status >= 200 && xhr.status < 300) {
            resolve();
          } else {
            let msg = `Erreur ${xhr.status}`;
            try {
              const p = JSON.parse(xhr.responseText);
              if (p.error) msg = p.error;
            } catch {}
            const err = new Error(msg);
            err.status = xhr.status;
            reject(err);
          }
        };
        xhr.onerror = () => reject(new Error("Erreur réseau pendant l'envoi"));
        xhr.send(file);
      });
    }

    async function runUploadQueue(fileList, ui, isGuest) {
      const files = Array.from(fileList || []);
      if (!files.length) return;
      const panel = $(ui.panel);
      const listEl = $(ui.list);
      const barEl = $(ui.bar);
      const pctEl = $(ui.pct);
      const titleEl = $(ui.title);
      panel.classList.remove("hidden");
      listEl.innerHTML = "";

      const totalBytes = files.reduce((a, f) => a + Math.max(f.size, 1), 0);
      let doneBytes = 0;
      const rows = files.map((f) => {
        const row = document.createElement("div");
        row.className = "upload-file-row";
        const l = document.createElement("span");
        l.textContent = f.name;
        const r = document.createElement("span");
        r.textContent = "En attente";
        row.append(l, r);
        listEl.appendChild(row);
        return { row, r };
      });

      titleEl.textContent = `Envoi de ${files.length} fichier${files.length > 1 ? "s" : ""}...`;
      for (let i = 0; i < files.length; i++) {
        const file = files[i];
        const { row, r } = rows[i];
        r.textContent = "0%";
        try {
          await uploadOne(file, (loaded, total) => {
            r.textContent = `${Math.round((loaded / Math.max(total, 1)) * 100)}%`;
            const overall = Math.min(100, Math.round(((doneBytes + loaded) / totalBytes) * 100));
            barEl.style.width = `${overall}%`;
            pctEl.textContent = `${overall}%`;
          });
          doneBytes += Math.max(file.size, 1);
          row.classList.add("done");
          r.textContent = "✓ Envoyé";
        } catch (err) {
          doneBytes += Math.max(file.size, 1);
          row.classList.add("error");
          r.textContent = `✕ ${err.message}`;
          if (err.status === 401) {
            await loadStatus();
            break;
          }
        }
      }
      barEl.style.width = "100%";
      pctEl.textContent = "100%";
      titleEl.textContent = "Transfert terminé";
      $(ui.input).value = "";
      if (!isGuest) {
        await loadMedia(true);
      }
    }

    async function openSettingsModal() {
      try {
        const s = await apiJson("/api/settings");
        const ss = s.slideshow || {};
        $("ss-layout").value = ss.layout_mode || "mosaic";
        $("ss-duration").value = ss.photo_duration_sec || 8;
        $("ss-shuffle").checked = ss.shuffle !== false;
        $("ss-mute").checked = !!ss.mute_videos;
        $("ss-clock").checked = ss.show_clock !== false;
        $("ss-folder-name").value = (s.gdrive && s.gdrive.folder_name) || "AppleTV-Souvenirs";
        $("allow-guest-upload").checked = !!s.allow_guest_upload;
        $("settings-msg").textContent = "";
        $("pin-change-msg").textContent = "";
        openModal("settings-modal");
      } catch (err) {
        alert(err.message);
      }
    }

    function clearSensitiveDom() {
      state.items = [];
      state.lastSig = null;
      $("gallery-grid").innerHTML = "";
      $("lightbox-content").innerHTML = "";
      $("gd-client-id").value = "";
      $("gd-client-secret").value = "";
      $("gd-auth-code-input").value = "";
      $("gd-code-box").classList.add("hidden");
      closeModal("settings-modal");
      closeLightbox();
    }

    function setupEvents() {
      document.querySelectorAll("[data-close]").forEach((b) => {
        b.addEventListener("click", () => closeModal(b.dataset.close));
      });
      $("lightbox-close").addEventListener("click", closeLightbox);
      $("lightbox").addEventListener("click", (e) => {
        if (e.target === $("lightbox")) closeLightbox();
      });

      $("master-setup-form").addEventListener("submit", async (e) => {
        e.preventDefault();
        const errEl = $("setup-error");
        errEl.classList.add("hidden");
        const p1 = $("setup-pin-input").value;
        const p2 = $("setup-pin-confirm").value;
        if (p1 !== p2) {
          errEl.textContent = "Les deux mots de passe ne correspondent pas.";
          errEl.classList.remove("hidden");
          return;
        }
        try {
          await apiJson("/api/auth/setup-master", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              setup_code: $("setup-code-input").value.trim(),
              new_pin: p1,
            }),
          });
          $("setup-code-input").value = "";
          $("setup-pin-input").value = "";
          $("setup-pin-confirm").value = "";
          await loadStatus();
          await loadMedia(true);
        } catch (err) {
          errEl.textContent = err.message;
          errEl.classList.remove("hidden");
        }
      });

      $("login-form").addEventListener("submit", async (e) => {
        e.preventDefault();
        const errEl = $("login-error");
        errEl.classList.add("hidden");
        try {
          await apiJson("/api/auth/login", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ pin: $("login-pin-input").value }),
          });
          $("login-pin-input").value = "";
          await loadStatus();
          await loadMedia(true);
        } catch (err) {
          errEl.textContent = err.message;
          errEl.classList.remove("hidden");
        }
      });

      $("lock-btn").addEventListener("click", async () => {
        await apiJson("/api/auth/logout", { method: "POST" });
        clearSensitiveDom();
        await loadStatus();
      });

      $("settings-btn").addEventListener("click", openSettingsModal);
      $("refresh-btn").addEventListener("click", async () => {
        await loadStatus();
        await loadMedia(true);
      });

      document.querySelectorAll(".tab").forEach((tab) => {
        tab.addEventListener("click", () => {
          document.querySelectorAll(".tab").forEach((t) => t.classList.remove("active"));
          tab.classList.add("active");
          state.filter = tab.dataset.filter;
          renderGallery();
        });
      });

      const masterUI = {
        panel: "upload-progress-panel",
        list: "upload-file-list",
        bar: "upload-overall-bar",
        pct: "upload-overall-pct",
        title: "upload-overall-title",
        input: "file-input",
      };
      const dropZone = $("drop-zone");
      const fileInput = $("file-input");
      $("pick-files-btn").addEventListener("click", () => fileInput.click());
      fileInput.addEventListener("change", () => runUploadQueue(fileInput.files, masterUI, false));
      ["dragenter", "dragover"].forEach((ev) => dropZone.addEventListener(ev, (e) => { e.preventDefault(); dropZone.classList.add("dragover"); }));
      ["dragleave", "drop"].forEach((ev) => dropZone.addEventListener(ev, (e) => { e.preventDefault(); dropZone.classList.remove("dragover"); }));
      dropZone.addEventListener("drop", (e) => {
        if (e.dataTransfer && e.dataTransfer.files) runUploadQueue(e.dataTransfer.files, masterUI, false);
      });

      const guestUI = {
        panel: "guest-progress-panel",
        list: "guest-file-list",
        bar: "guest-overall-bar",
        pct: "guest-overall-pct",
        title: "guest-overall-title",
        input: "guest-file-input",
      };
      const guestInput = $("guest-file-input");
      $("guest-pick-btn").addEventListener("click", () => guestInput.click());
      guestInput.addEventListener("change", () => runUploadQueue(guestInput.files, guestUI, true));

      $("gdrive-connect-btn").addEventListener("click", async () => {
        const errEl = $("gdrive-error");
        errEl.classList.add("hidden");
        try {
          const res = await apiJson("/api/gdrive/auth-start", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              client_id: $("gd-client-id").value.trim(),
              client_secret: $("gd-client-secret").value.trim(),
              folder_name: $("gd-folder-name").value.trim() || "AppleTV-Souvenirs",
            }),
          });
          $("gd-code-box").classList.remove("hidden");
          $("gd-auth-link").href = res.auth_url;
        } catch (err) {
          errEl.textContent = err.message;
          errEl.classList.remove("hidden");
        }
      });

      $("gd-exchange-btn").addEventListener("click", async () => {
        const errEl = $("gdrive-error");
        errEl.classList.add("hidden");
        try {
          await apiJson("/api/gdrive/exchange-code", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ code: $("gd-auth-code-input").value.trim() }),
          });
          $("gd-code-box").classList.add("hidden");
          $("gd-auth-code-input").value = "";
          await loadStatus();
          await loadMedia(true);
        } catch (err) {
          errEl.textContent = err.message;
          errEl.classList.remove("hidden");
        }
      });

      $("save-folder-btn").addEventListener("click", async () => {
        const errEl = $("gdrive-error");
        errEl.classList.add("hidden");
        try {
          await apiJson("/api/settings", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ gdrive_folder: $("gd-folder-name").value.trim() }),
          });
          await loadStatus();
          await loadMedia(true);
        } catch (err) {
          errEl.textContent = err.message;
          errEl.classList.remove("hidden");
        }
      });

      $("gdrive-disconnect-btn").addEventListener("click", async () => {
        if (!confirm("Déconnecter ce dossier Google Drive ?")) return;
        await apiJson("/api/gdrive/disconnect", { method: "POST" });
        await loadStatus();
        await loadMedia(true);
      });

      $("save-settings-btn").addEventListener("click", async () => {
        const msg = $("settings-msg");
        msg.textContent = "Enregistrement...";
        try {
          await apiJson("/api/settings", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              gdrive_folder: $("ss-folder-name").value.trim(),
              allow_guest_upload: $("allow-guest-upload").checked,
              slideshow: {
                layout_mode: $("ss-layout").value || "mosaic",
                photo_duration_sec: Number($("ss-duration").value) || 8,
                shuffle: $("ss-shuffle").checked,
                mute_videos: $("ss-mute").checked,
                show_clock: $("ss-clock").checked,
              },
            }),
          });
          msg.textContent = "✓ Réglages enregistrés";
          await loadStatus();
          await loadMedia(true);
        } catch (err) {
          msg.textContent = `✕ ${err.message}`;
        }
      });

      $("change-pin-btn").addEventListener("click", async () => {
        const msg = $("pin-change-msg");
        msg.textContent = "";
        try {
          await apiJson("/api/auth/set-pin", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              current_pin: $("pin-current").value,
              new_pin: $("pin-new").value,
            }),
          });
          $("pin-current").value = "";
          $("pin-new").value = "";
          msg.textContent = "✓ Mot de passe Maître mis à jour";
          await loadStatus();
        } catch (err) {
          msg.textContent = `✕ ${err.message}`;
        }
      });

      $("revoke-sessions-btn").addEventListener("click", async () => {
        const msg = $("pin-change-msg");
        msg.textContent = "";
        try {
          await apiJson("/api/auth/revoke-sessions", { method: "POST" });
          msg.textContent = "✓ Tous les autres appareils ont été déconnectés";
        } catch (err) {
          msg.textContent = `✕ ${err.message}`;
        }
      });
    }

    async function init() {
      setupEvents();
      await loadStatus();
      await loadMedia();
      setInterval(() => {
        if (document.visibilityState === "visible") loadMedia(false);
      }, 45000);
    }

    init();
  })();
  </script>
</body>
</html>
"""#
}
