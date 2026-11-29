(() => {
  const state = {
    status: null,
    items: [],
    lastSignature: null,
    filter: "all",
    pendingAction: null,
  };

  const $ = (id) => document.getElementById(id);

  function itemsSignature(list) {
    return (list || [])
      .map((it) => `${it.id}:${it.size || 0}:${it.mtime || 0}:${it.name || ""}`)
      .join("|");
  }

  function isHeicItem(item) {
    const mime = (item && item.mime_type ? item.mime_type : "").toLowerCase();
    const name = item && item.name ? item.name : "";
    return mime === "image/heic" || mime === "image/heif" || /\.(heic|heif|hif)$/i.test(name);
  }

  function formatBytes(bytes) {
    if (!bytes || bytes <= 0) return "0 o";
    const units = ["o", "Ko", "Mo", "Go", "To"];
    let idx = 0;
    let val = bytes;
    while (val >= 1024 && idx < units.length - 1) {
      val /= 1024;
      idx += 1;
    }
    return `${val < 10 && idx > 0 ? val.toFixed(1) : Math.round(val)} ${units[idx]}`;
  }

  async function apiJson(url, opts = {}) {
    const res = await fetch(url, {
      credentials: "same-origin",
      ...opts,
    });
    const text = await res.text();
    let data = {};
    try {
      data = text ? JSON.parse(text) : {};
    } catch {
      data = { error: text || "Réponse invalide" };
    }
    if (!res.ok) {
      const err = new Error(data.error || `Erreur HTTP ${res.status}`);
      err.status = res.status;
      err.data = data;
      throw err;
    }
    return data;
  }

  function openModal(id) {
    $(id).classList.remove("hidden");
  }

  function closeModal(id) {
    $(id).classList.add("hidden");
  }

  function promptPinThen(action) {
    if (state.status && state.status.authenticated) {
      action();
      return;
    }
    state.pendingAction = action;
    $("pin-error").classList.add("hidden");
    $("pin-input").value = "";
    openModal("pin-modal");
    setTimeout(() => $("pin-input").focus(), 50);
  }

  async function loadStatus() {
    const status = await apiJson("/api/status");
    state.status = status;

    const pill = $("storage-pill");
    const driveAlert = $("gdrive-alert-banner");
    const driveAlertText = $("gdrive-alert-text");
    const openDriveBtn = $("open-drive-btn");
    const folderLabel = status.gdrive_folder_name || "AppleTV-Souvenirs";
    const folderUrl = status.gdrive_folder_url || "";

    pill.classList.remove("ok", "warn");
    if (!status.gdrive_connected) {
      pill.textContent = "⚠️ Drive : Non connecté";
      pill.classList.add("warn");
      driveAlertText.innerHTML =
        "☁️ Connectez votre Google Drive dans <strong>Réglages</strong> pour activer le stockage Cloud (0 Mo sur le Raspberry Pi).";
      driveAlert.classList.remove("hidden");
      openDriveBtn.classList.add("hidden");
    } else if (status.gdrive_needs_reauth) {
      pill.textContent = "⚠️ Drive : Reconnexion requise";
      pill.classList.add("warn");
      driveAlertText.innerHTML =
        "🔑 Reconnectez Google Drive une fois dans <strong>Réglages</strong> pour voir automatiquement les vidéos ajoutées directement dans Google Drive.";
      driveAlert.classList.remove("hidden");
      if (folderUrl) {
        openDriveBtn.href = folderUrl;
        openDriveBtn.textContent = `📂 Ouvrir « ${folderLabel} » dans Drive`;
        openDriveBtn.classList.remove("hidden");
      } else {
        openDriveBtn.classList.add("hidden");
      }
    } else {
      pill.textContent = `☁️ Google Drive • ${folderLabel}`;
      pill.classList.add("ok");
      driveAlert.classList.add("hidden");
      if (folderUrl) {
        openDriveBtn.href = folderUrl;
        openDriveBtn.textContent = `📂 Ouvrir « ${folderLabel} » dans Drive`;
        openDriveBtn.classList.remove("hidden");
      } else {
        openDriveBtn.classList.add("hidden");
      }
    }

    const authBtn = $("auth-btn");
    if (status.authenticated) {
      authBtn.textContent = "🔓 Déverrouillé";
      authBtn.title = "Cliquez pour verrouiller la session";
    } else {
      authBtn.textContent = "🔒 Verrouillé";
      authBtn.title = "Cliquez pour entrer le code PIN";
    }

    $("default-pin-banner").classList.toggle("hidden", !status.pin_is_default);

    $("lan-url-text").textContent = status.lan_url;
    $("qr-img").src = `/api/qr.svg?text=${encodeURIComponent(status.lan_url)}`;
    $("atv-server-url").textContent = status.lan_url;
    $("atv-webdav-url").textContent = status.webdav_url;
    $("atv-m3u-url").textContent = status.playlist_url;
    $("atv-tv-url").textContent = status.tv_url;
  }

  async function loadMedia(forceRefresh = false) {
    try {
      const url = forceRefresh ? "/api/media?refresh=1" : "/api/media";
      const data = await apiJson(url);
      const nextItems = data.items || [];
      const nextSig = itemsSignature(nextItems);
      if (nextSig !== state.lastSignature || forceRefresh) {
        state.items = nextItems;
        state.lastSignature = nextSig;
        renderGallery();
      }
    } catch (err) {
      if (err.status === 401) {
        state.items = [];
        state.lastSignature = null;
        $("gallery-grid").innerHTML = "";
        $("empty-state").classList.remove("hidden");
        $("empty-state").innerHTML = "<p>🔒 Mode privé activé : déverrouillez avec le code PIN pour afficher la galerie.</p>";
        return;
      }
      console.error(err);
    }
  }

  function renderGallery() {
    const grid = $("gallery-grid");
    const empty = $("empty-state");
    const filtered = state.items.filter((item) => state.filter === "all" || item.kind === state.filter);

    const totalSize = filtered.reduce((acc, i) => acc + (i.size || 0), 0);
    $("gallery-stats").textContent = `${filtered.length} fichier${filtered.length > 1 ? "s" : ""} • ${formatBytes(totalSize)}`;

    if (filtered.length === 0) {
      grid.innerHTML = "";
      empty.classList.remove("hidden");
      if (state.status && !state.status.gdrive_connected) {
        empty.innerHTML = "<p>☁️ Google Drive n'est pas encore connecté. Ouvrez <strong>⚙️ Réglages</strong> pour lier votre dossier Google Drive.</p>";
      } else {
        empty.innerHTML = "<p>Aucun média dans cette vue. Ajoutez vos photos ou vidéos ici ou directement dans Google Drive !</p>";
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

      if (item.kind === "image") {
        const img = document.createElement("img");
        img.loading = "lazy";
        img.alt = item.name;
        const baseThumb = `/api/thumb/${encodeURIComponent(item.id)}?size=480`;
        let retriedHeic = false;
        img.src = baseThumb;
        img.onerror = () => {
          if (isHeicItem(item)) {
            if (!retriedHeic) {
              retriedHeic = true;
              setTimeout(() => {
                img.src = `${baseThumb}&t=${Date.now()}`;
              }, 1500);
              return;
            }
            const ph = document.createElement("div");
            ph.className = "video-placeholder";
            ph.textContent = "🖼️";
            img.replaceWith(ph);
            return;
          }
          img.onerror = null;
          img.src = `/media/${encodeURIComponent(item.id)}`;
        };
        wrap.appendChild(img);
      } else {
        const img = document.createElement("img");
        img.loading = "lazy";
        img.alt = item.name;
        img.src = `/api/thumb/${encodeURIComponent(item.id)}`;
        img.onerror = () => {
          wrap.innerHTML = '<div class="video-placeholder">🎬</div>';
        };
        wrap.appendChild(img);
      }

      const badge = document.createElement("span");
      badge.className = "media-badge";
      badge.textContent = item.kind === "video" ? "▶ Vidéo" : "Photo";
      wrap.appendChild(badge);

      const delBtn = document.createElement("button");
      delBtn.className = "media-delete";
      delBtn.type = "button";
      delBtn.title = "Supprimer";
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
      nameEl.title = item.name;
      nameEl.textContent = item.name;
      const sizeEl = document.createElement("span");
      sizeEl.className = "media-size";
      sizeEl.textContent = formatBytes(item.size);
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
      img.src = isHeicItem(item) ? `/api/thumb/${encodeURIComponent(item.id)}?size=2048` : mediaUrl;
      img.alt = item.name;
      container.appendChild(img);
    }
    $("lightbox-caption").textContent = `${item.name} (${formatBytes(item.size)})`;
    openModal("lightbox");
  }

  function closeLightbox() {
    $("lightbox-content").innerHTML = "";
    closeModal("lightbox");
  }

  function confirmDelete(item) {
    promptPinThen(async () => {
      if (!confirm(`Supprimer « ${item.name} » ?`)) return;
      try {
        await apiJson(`/api/media/${encodeURIComponent(item.id)}`, { method: "DELETE" });
        await loadMedia();
      } catch (err) {
        if (err.status === 401) {
          state.status.authenticated = false;
          promptPinThen(() => confirmDelete(item));
        } else {
          alert(err.message);
        }
      }
    });
  }

  function uploadFiles(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;
    promptPinThen(() => runUploadQueue(files));
  }

  function uploadOneFile(file, onProgress) {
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
            const parsed = JSON.parse(xhr.responseText);
            if (parsed.error) msg = parsed.error;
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

  async function runUploadQueue(files) {
    const panel = $("upload-progress-panel");
    const listEl = $("upload-file-list");
    const barEl = $("upload-overall-bar");
    const pctEl = $("upload-overall-pct");
    const titleEl = $("upload-overall-title");

    panel.classList.remove("hidden");
    listEl.innerHTML = "";

    const totalBytes = files.reduce((acc, f) => acc + Math.max(f.size, 1), 0);
    let finishedBytes = 0;

    const rows = files.map((f) => {
      const row = document.createElement("div");
      row.className = "upload-file-row";
      const left = document.createElement("span");
      left.textContent = f.name;
      const right = document.createElement("span");
      right.textContent = "En attente";
      row.append(left, right);
      listEl.appendChild(row);
      return { row, right };
    });

    titleEl.textContent = `Envoi de ${files.length} fichier${files.length > 1 ? "s" : ""}...`;

    for (let i = 0; i < files.length; i++) {
      const file = files[i];
      const { row, right } = rows[i];
      right.textContent = "0%";
      try {
        await uploadOneFile(file, (loaded, total) => {
          const filePct = Math.round((loaded / Math.max(total, 1)) * 100);
          right.textContent = `${filePct}%`;
          const overallPct = Math.min(100, Math.round(((finishedBytes + loaded) / totalBytes) * 100));
          barEl.style.width = `${overallPct}%`;
          pctEl.textContent = `${overallPct}%`;
        });
        finishedBytes += Math.max(file.size, 1);
        row.classList.add("done");
        right.textContent = "✓ Envoyé";
      } catch (err) {
        finishedBytes += Math.max(file.size, 1);
        row.classList.add("error");
        right.textContent = `✕ ${err.message}`;
        if (err.status === 401) {
          state.status.authenticated = false;
          await loadStatus();
          break;
        }
      }
    }

    barEl.style.width = "100%";
    pctEl.textContent = "100%";
    titleEl.textContent = "Transfert terminé";
    $("file-input").value = "";
    await loadMedia();
  }

  async function openSettingsModal() {
    promptPinThen(async () => {
      try {
        const s = await apiJson("/api/settings");
        $("require-pin-read").checked = !!s.require_pin_for_read;

        const ss = s.slideshow || {};
        $("ss-layout").value = ss.layout_mode || "mosaic";
        $("ss-duration").value = ss.photo_duration_sec || 8;
        $("ss-shuffle").checked = ss.shuffle !== false;
        $("ss-mute").checked = !!ss.mute_videos;
        $("ss-clock").checked = ss.show_clock !== false;
        $("ss-qr").checked = !!ss.show_qr_on_tv;

        const gd = s.gdrive || {};
        $("gd-client-id").value = gd.client_id || "";
        $("gd-client-secret").value = "";
        $("gd-client-secret").placeholder = gd.has_client_secret ? "•••••••• (déjà enregistré)" : "GOCSPX-...";
        $("gd-folder-name").value = gd.folder_name || "AppleTV-Souvenirs";
        updateGdriveStatusBadge(!!gd.connected, gd.scope_mode, gd.folder_url, gd.folder_name);

        $("gd-code-box").classList.add("hidden");
        $("gdrive-error").classList.add("hidden");
        $("settings-msg").textContent = "";
        $("pin-change-msg").textContent = "";

        openModal("settings-modal");
      } catch (err) {
        if (err.status === 401) {
          state.status.authenticated = false;
          openSettingsModal();
        } else {
          alert(err.message);
        }
      }
    });
  }

  function updateGdriveStatusBadge(connected, scopeMode, folderUrl = "", folderName = "") {
    const badge = $("gdrive-status-badge");
    const disBtn = $("gdrive-disconnect-btn");
    const openLink = $("gd-open-folder-link");
    badge.classList.remove("ok", "warn");
    if (connected) {
      if (scopeMode === "full") {
        badge.textContent = `✓ Connecté (${folderName || "AppleTV-Souvenirs"} — synchronisation directe active)`;
        badge.classList.add("ok");
      } else {
        badge.textContent =
          "⚠️ Reconnexion requise : cliquez sur Connecter Google Drive pour autoriser la lecture des vidéos ajoutées directement dans Drive";
        badge.classList.add("warn");
      }
      if (folderUrl) {
        openLink.href = folderUrl;
        openLink.classList.remove("hidden");
      } else {
        openLink.classList.add("hidden");
      }
      disBtn.classList.remove("hidden");
    } else {
      badge.textContent = "Non connecté";
      openLink.classList.add("hidden");
      disBtn.classList.add("hidden");
    }
  }

  function setupEvents() {
    document.querySelectorAll("[data-close]").forEach((btn) => {
      btn.addEventListener("click", () => closeModal(btn.dataset.close));
    });

    $("lightbox-close").addEventListener("click", closeLightbox);
    $("lightbox").addEventListener("click", (e) => {
      if (e.target === $("lightbox")) closeLightbox();
    });

    $("auth-btn").addEventListener("click", async () => {
      if (state.status && state.status.authenticated) {
        await apiJson("/api/auth/logout", { method: "POST" });
        await loadStatus();
        await loadMedia();
      } else {
        promptPinThen(() => {});
      }
    });

    $("pin-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      $("pin-error").classList.add("hidden");
      try {
        await apiJson("/api/auth/login", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ pin: $("pin-input").value }),
        });
        closeModal("pin-modal");
        await loadStatus();
        await loadMedia();
        const act = state.pendingAction;
        state.pendingAction = null;
        if (typeof act === "function") act();
      } catch (err) {
        $("pin-error").textContent = err.message;
        $("pin-error").classList.remove("hidden");
      }
    });

    $("appletv-btn").addEventListener("click", () => openModal("appletv-modal"));
    $("settings-btn").addEventListener("click", openSettingsModal);
    $("banner-settings-btn").addEventListener("click", openSettingsModal);
    $("gdrive-alert-btn").addEventListener("click", openSettingsModal);
    $("refresh-btn").addEventListener("click", async () => {
      await loadStatus();
      await loadMedia(true);
    });

    $("copy-lan-btn").addEventListener("click", () => copyText($("lan-url-text").textContent, $("copy-lan-btn")));
    document.querySelectorAll(".copy-target").forEach((btn) => {
      btn.addEventListener("click", () => copyText($(btn.dataset.target).textContent, btn));
    });

    document.querySelectorAll(".tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        document.querySelectorAll(".tab").forEach((t) => t.classList.remove("active"));
        tab.classList.add("active");
        state.filter = tab.dataset.filter;
        renderGallery();
      });
    });

    const dropZone = $("drop-zone");
    const fileInput = $("file-input");
    $("pick-files-btn").addEventListener("click", () => {
      promptPinThen(() => fileInput.click());
    });
    fileInput.addEventListener("change", () => uploadFiles(fileInput.files));

    ["dragenter", "dragover"].forEach((evName) => {
      dropZone.addEventListener(evName, (e) => {
        e.preventDefault();
        dropZone.classList.add("dragover");
      });
    });
    ["dragleave", "drop"].forEach((evName) => {
      dropZone.addEventListener(evName, (e) => {
        e.preventDefault();
        dropZone.classList.remove("dragover");
      });
    });
    dropZone.addEventListener("drop", (e) => {
      if (e.dataTransfer && e.dataTransfer.files) {
        uploadFiles(e.dataTransfer.files);
      }
    });

    $("save-settings-btn").addEventListener("click", async () => {
      const msg = $("settings-msg");
      msg.textContent = "Enregistrement...";
      try {
        const res = await apiJson("/api/settings", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            gdrive_folder: $("gd-folder-name").value.trim(),
            require_pin_for_read: $("require-pin-read").checked,
            slideshow: {
              layout_mode: $("ss-layout").value || "mosaic",
              photo_duration_sec: Number($("ss-duration").value) || 8,
              shuffle: $("ss-shuffle").checked,
              mute_videos: $("ss-mute").checked,
              show_clock: $("ss-clock").checked,
              show_qr_on_tv: $("ss-qr").checked,
            },
          }),
        });
        const st = res.status || {};
        if (st.gdrive_folder_name) {
          $("gd-folder-name").value = st.gdrive_folder_name;
        }
        updateGdriveStatusBadge(!!st.gdrive_connected, st.gdrive_scope_mode, st.gdrive_folder_url, st.gdrive_folder_name);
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
        await apiJson("/api/auth/change-pin", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            current_pin: $("pin-current").value,
            new_pin: $("pin-new").value,
          }),
        });
        $("pin-current").value = "";
        $("pin-new").value = "";
        msg.textContent = "✓ Code PIN mis à jour !";
        await loadStatus();
      } catch (err) {
        msg.textContent = `✕ ${err.message}`;
      }
    });

    $("gdrive-connect-btn").addEventListener("click", async () => {
      const errEl = $("gdrive-error");
      errEl.classList.add("hidden");
      try {
        const res = await apiJson("/api/gdrive/device-start", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            client_id: $("gd-client-id").value.trim(),
            client_secret: $("gd-client-secret").value.trim(),
            folder_name: $("gd-folder-name").value.trim() || "AppleTV-Souvenirs",
            full_access: true,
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
        const res = await apiJson("/api/gdrive/exchange-code", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ code: $("gd-auth-code-input").value.trim() }),
        });
        $("gd-code-box").classList.add("hidden");
        $("gd-auth-code-input").value = "";
        if (res.folder_name) {
          $("gd-folder-name").value = res.folder_name;
        }
        updateGdriveStatusBadge(true, res.scope_mode, res.folder_url, res.folder_name);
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
      updateGdriveStatusBadge(false);
      await loadStatus();
      await loadMedia(true);
    });
  }

  async function copyText(text, btn) {
    try {
      await navigator.clipboard.writeText(text);
      const orig = btn.textContent;
      btn.textContent = "✓ Copié";
      setTimeout(() => {
        btn.textContent = orig;
      }, 1500);
    } catch {
      prompt("Copiez l'adresse :", text);
    }
  }

  async function init() {
    setupEvents();
    await loadStatus();
    await loadMedia();
    setInterval(() => {
      if (document.visibilityState === "visible") {
        loadMedia(false);
      }
    }, 15000);
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") {
        loadStatus().catch(() => {});
        loadMedia(true);
      }
    });
  }

  init();
})();
