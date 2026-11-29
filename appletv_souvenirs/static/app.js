(() => {
  const state = {
    status: null,
    items: [],
    filter: "all",
    pendingAction: null,
    pollTimer: null,
  };

  const $ = (id) => document.getElementById(id);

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
    if (id === "settings-modal") {
      stopDevicePoll();
    }
  }

  function stopDevicePoll() {
    if (state.pollTimer) {
      clearInterval(state.pollTimer);
      state.pollTimer = null;
    }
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
    if (status.storage_mode === "gdrive") {
      pill.textContent = "☁️ Google Drive 5 To";
      pill.classList.add("ok");
    } else {
      pill.textContent = "📁 Stockage Local";
      pill.classList.remove("ok");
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
      state.items = data.items || [];
      renderGallery();
    } catch (err) {
      if (err.status === 401) {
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
      empty.innerHTML = "<p>Aucun média dans cette vue. Ajoutez vos photos ou vidéos ci-dessus !</p>";
      return;
    }

    empty.classList.add("hidden");
    grid.innerHTML = "";

    const isGdrive = state.status && state.status.storage_mode === "gdrive";

    for (const item of filtered) {
      const card = document.createElement("div");
      card.className = "media-card";

      const wrap = document.createElement("div");
      wrap.className = "media-thumb-wrap";

      if (item.kind === "image") {
        const img = document.createElement("img");
        img.loading = "lazy";
        img.alt = item.name;
        img.src = isGdrive ? `/api/thumb/${encodeURIComponent(item.id)}` : `/media/${encodeURIComponent(item.id)}`;
        img.onerror = () => {
          img.src = `/media/${encodeURIComponent(item.id)}`;
        };
        wrap.appendChild(img);
      } else if (isGdrive) {
        const img = document.createElement("img");
        img.loading = "lazy";
        img.alt = item.name;
        img.src = `/api/thumb/${encodeURIComponent(item.id)}`;
        img.onerror = () => {
          wrap.innerHTML = '<div class="video-placeholder">🎬</div>';
        };
        wrap.appendChild(img);
      } else {
        const vid = document.createElement("video");
        vid.preload = "metadata";
        vid.muted = true;
        vid.playsInline = true;
        vid.src = `/media/${encodeURIComponent(item.id)}#t=0.5`;
        wrap.appendChild(vid);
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
    const url = `/media/${encodeURIComponent(item.id)}/${encodeURIComponent(item.name)}`;
    if (item.kind === "video") {
      const vid = document.createElement("video");
      vid.src = url;
      vid.controls = true;
      vid.autoplay = true;
      vid.playsInline = true;
      container.appendChild(vid);
    } else {
      const img = document.createElement("img");
      img.src = url;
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
        const mode = s.storage_mode || "local";
        document.querySelectorAll('input[name="storage_mode"]').forEach((r) => {
          r.checked = r.value === mode;
        });
        toggleStorageBoxes(mode);
        $("local-dir-input").value = s.local_dir || "";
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
        $("gd-full-access").checked = gd.scope_mode ? gd.scope_mode === "full" : true;
        updateGdriveStatusBadge(!!gd.connected, gd.scope_mode);

        $("gd-device-box").classList.add("hidden");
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

  function updateGdriveStatusBadge(connected, scopeMode) {
    const badge = $("gdrive-status-badge");
    const disBtn = $("gdrive-disconnect-btn");
    if (connected) {
      badge.textContent =
        scopeMode === "full"
          ? "✓ Connecté (App + Google Drive direct)"
          : "✓ Connecté (Ajouts via cette page uniquement — cochez l'option ci-dessous et reconnectez pour lire aussi Drive direct)";
      badge.classList.add("ok");
      disBtn.classList.remove("hidden");
    } else {
      badge.textContent = "Non connecté";
      badge.classList.remove("ok");
      disBtn.classList.add("hidden");
    }
  }

  function toggleStorageBoxes(mode) {
    $("local-settings-box").classList.toggle("hidden", mode !== "local");
    $("gdrive-settings-box").classList.toggle("hidden", mode !== "gdrive");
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
    $("refresh-btn").addEventListener("click", () => loadMedia(true));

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

    document.querySelectorAll('input[name="storage_mode"]').forEach((r) => {
      r.addEventListener("change", () => toggleStorageBoxes(r.value));
    });

    $("save-settings-btn").addEventListener("click", async () => {
      const msg = $("settings-msg");
      msg.textContent = "Enregistrement...";
      const mode = document.querySelector('input[name="storage_mode"]:checked').value;
      try {
        await apiJson("/api/settings", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            storage_mode: mode,
            local_dir: $("local-dir-input").value.trim(),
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
        msg.textContent = "✓ Réglages enregistrés";
        await loadStatus();
        await loadMedia();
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
      stopDevicePoll();
      try {
        const res = await apiJson("/api/gdrive/device-start", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            client_id: $("gd-client-id").value.trim(),
            client_secret: $("gd-client-secret").value.trim(),
            folder_name: $("gd-folder-name").value.trim() || "AppleTV-Souvenirs",
            full_access: $("gd-full-access").checked,
          }),
        });

        if (res.mode === "device") {
          $("gd-code-box").classList.add("hidden");
          $("gd-device-box").classList.remove("hidden");
          $("gd-verify-link").href = res.verification_url;
          $("gd-verify-link").textContent = res.verification_url;
          $("gd-user-code").textContent = res.user_code;
          $("gd-poll-status").textContent = "En attente de votre validation sur Google...";
          const intervalMs = Math.max(3, res.interval || 5) * 1000;
          state.pollTimer = setInterval(async () => {
            try {
              const p = await apiJson("/api/gdrive/device-poll", { method: "POST" });
              if (p.status === "connected") {
                stopDevicePoll();
                $("gd-device-box").classList.add("hidden");
                updateGdriveStatusBadge(true, p.scope_mode);
                await loadStatus();
                await loadMedia();
              } else if (p.status !== "pending") {
                stopDevicePoll();
                errEl.textContent = p.error || "Erreur d'autorisation Google";
                errEl.classList.remove("hidden");
              }
            } catch (pollErr) {
              stopDevicePoll();
              errEl.textContent = pollErr.message;
              errEl.classList.remove("hidden");
            }
          }, intervalMs);
        } else {
          $("gd-device-box").classList.add("hidden");
          $("gd-code-box").classList.remove("hidden");
          $("gd-auth-link").href = res.auth_url;
        }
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
        updateGdriveStatusBadge(true, res.scope_mode);
        await loadStatus();
        await loadMedia();
      } catch (err) {
        errEl.textContent = err.message;
        errEl.classList.remove("hidden");
      }
    });

    $("gdrive-disconnect-btn").addEventListener("click", async () => {
      if (!confirm("Déconnecter Google Drive et revenir au stockage local ?")) return;
      await apiJson("/api/gdrive/disconnect", { method: "POST" });
      updateGdriveStatusBadge(false);
      document.querySelector('input[name="storage_mode"][value="local"]').checked = true;
      toggleStorageBoxes("local");
      await loadStatus();
      await loadMedia();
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
  }

  init();
})();
