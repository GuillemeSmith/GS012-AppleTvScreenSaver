# Apple TV Souvenirs — Serveur Média Wi-Fi Local

Un serveur ultra-léger (**~20 Mo de RAM**, **0 % de CPU au repos**, aucune dépendance externe) conçu pour afficher vos **photos et vidéos** sur votre **Apple TV**, uniquement depuis votre réseau Wi-Fi local, avec :

- 📱 **Page d'ajout Wi-Fi protégée par code PIN** (QR code à scanner depuis n'importe quel téléphone sur le Wi-Fi, glisser-déposer, barre de progression, compatible gros fichiers 4K `.MOV`/`.MP4`/`.HEIC`).
- ☁️ **Compatible Google Drive 5 To (Google AI Pro)** : envoyez et streamez directement depuis un dossier dédié `AppleTV-Souvenirs` sur votre Google Drive (**0 Mo stocké sur la carte SD du Raspberry Pi**), ou utilisez un simple dossier local.
- 🔒 **Strictement limité au Wi-Fi local** : toute adresse IP publique est automatiquement bloquée (`403 Forbidden`), et l'ajout/suppression/réglages sont protégés par un code PIN (avec blocage anti-bruteforce).
- 📺 **Compatible Apple TV gratuitement** : serveur **WebDAV** intégré (`/webdav/`), playlist **M3U** (`/playlist.m3u`), et lecteur diaporama plein écran **Ken Burns + Vidéos** (`/tv`).

---

## Option A — Installer sur votre Raspberry Pi avec Home Assistant (Recommandé)

Votre Raspberry Pi qui fait déjà tourner Home Assistant peut héberger ce serveur sans aucun effort (~20 Mo de RAM).

### Via GitHub (depuis l'interface Home Assistant, même à distance)
1. Assurez-vous que votre dépôt GitHub `https://github.com/GuillemeSmith/GS012-AppleTvScreenSaver` est **Public** et à jour (`git push`).
2. Dans Home Assistant, allez dans **Paramètres → Modules complémentaires → Boutique des modules complémentaires**.
3. Cliquez sur les **trois points (⋮) en haut à droite → Dépôts**.
4. Collez l'URL `https://github.com/GuillemeSmith/GS012-AppleTvScreenSaver`, cliquez sur **Ajouter**, puis fermez et actualisez la page.
5. Dans la boutique, ouvrez **Apple TV Souvenirs (Serveur Média Local)** puis cliquez sur **Installer**.
6. Dans l'onglet **Configuration**, changez `initial_pin` (par défaut `1234`) si souhaité et cliquez sur **Enregistrer**.
7. Dans l'onglet **Infos**, activez **Démarrer au démarrage** (et **Watchdog**) puis cliquez sur **Démarrer**.
8. Depuis votre réseau Wi-Fi local, cliquez sur **Ouvrir l'interface Web** (ou allez sur `http://<IP_DE_VOTRE_PI>:8090`).

*(Alternative locale sans GitHub : copiez le sous-dossier `appletv_souvenirs` dans `/addons/appletv_souvenirs` sur votre Raspberry Pi via Samba/SSH/Studio Code Server, puis cliquez sur **⋮ → Rechercher les mises à jour** dans la boutique des modules complémentaires.)*

---

## Option B — Lancer sur votre PC Windows

1. Double-cliquez sur **`lancer_windows.bat`** (ouvre automatiquement l'interface web dans votre navigateur).
2. *(Optionnel)* Pour le lancer silencieusement en arrière-plan sans fenêtre noire, double-cliquez sur **`lancer_arriere_plan_windows.vbs`**.
3. *(Optionnel)* Pour qu'il démarre tout seul avec Windows, lancez **`activer_demarrage_auto_windows.bat`**.
4. Si le pare-feu Windows demande l'autorisation pour Python sur le **Réseau privé**, acceptez pour que votre téléphone et l'Apple TV puissent s'y connecter sur le Wi-Fi.

---

## Connecter votre stockage Google Drive 5 To (Google AI Pro)

### Méthode 1 — Directement dans le Cloud (idéal sur Raspberry Pi, 0 Mo local)
1. Ouvrez l'interface Web → **⚙️ Réglages**.
2. Sélectionnez **Google Drive Cloud (5 To)**.
3. Suivez le mini-guide intégré dans la fenêtre Réglages (création d'un projet gratuit sur *Google Cloud Console*, activation de *Google Drive API*, création d'un *ID client OAuth* de type **Téléviseurs et appareils à saisie limitée**).
4. Entrez votre `Client ID` et `Client Secret` puis cliquez sur **Connecter Google Drive**.
5. Le serveur utilise uniquement la permission restreinte `drive.file` : il n'a accès qu'à son propre dossier `AppleTV-Souvenirs`.

### Méthode 2 — Via Google Drive pour ordinateur (sur PC Windows uniquement)
Si vous utilisez déjà *Google Drive pour ordinateur* sur Windows (ex. lecteur `G:\`), laissez le mode sur **Dossier local** et indiquez simplement `G:\Mon Drive\AppleTV-Souvenirs` dans **Réglages**.

---

## Afficher sur l'Apple TV (gratuitement)

1. **VLC ou Owlfiles sur Apple TV (100 % gratuit — Photos + Vidéos)** :
   - Installez **Owlfiles** ou **VLC** depuis l'App Store de l'Apple TV.
   - Ajoutez un serveur **WebDAV** avec l'URL affichée dans l'app (`http://<IP_LOCALE>:8090/webdav/`), ou ouvrez `http://<IP_LOCALE>:8090/playlist.m3u` dans *VLC → Flux réseau*.
2. **AirPlay + Mode TV (`/tv`)** :
   - Ouvrez `http://<IP_LOCALE>:8090/tv` sur un iPhone, iPad ou Mac et envoyez l'affichage vers l'Apple TV via **AirPlay** (transitions fondues, effet Ken Burns sur les photos, enchaînement automatique des vidéos).
3. **Économiseur d'écran natif Apple TV (Photos uniquement)** :
   - Apple limite le screensaver système natif aux photos via **iCloud** ou **Partage à domicile iTunes** (sur Windows/Mac, pointez iTunes vers le dossier de médias local du serveur), ou via l'app gratuite **TV Gallery for Google Photos**.
