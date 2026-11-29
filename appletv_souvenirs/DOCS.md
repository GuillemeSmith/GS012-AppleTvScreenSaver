# Apple TV Souvenirs (Serveur Média Local)

Serveur ultra-léger (~20 Mo de RAM) réservé au Wi-Fi local pour envoyer et afficher vos photos et vidéos sur votre Apple TV, avec prise en charge de Google Drive (0 Mo stocké sur la carte SD du Raspberry Pi).

## Configuration de l'add-on

- `port` *(défaut : `8090`)* : port d'écoute HTTP sur le réseau local.
- `initial_pin` *(défaut : `1234`)* : code PIN initial utilisé pour protéger l'ajout, la suppression et les réglages. Pensez à le modifier avant le premier démarrage.

## Connecter Google Drive (0 Mo sur le Raspberry Pi)

1. Créez un projet gratuit sur [Google Cloud Console](https://console.cloud.google.com/) et activez **Google Drive API**.
2. Dans **Écran de consentement OAuth**, choisissez **Externe** et ajoutez votre adresse email en **Utilisateur test**.
3. Dans **Identifiants → Créer → ID client OAuth**, sélectionnez **Téléviseurs et appareils à saisie limitée**.
4. Ouvrez l'interface Web du serveur depuis votre Wi-Fi local (`http://<IP_DU_PI>:8090`), entrez votre PIN puis ouvrez **⚙️ Réglages**.
5. Choisissez **Google Drive Cloud (5 To — 0 Mo sur le serveur)**, saisissez votre `Client ID` et `Client Secret`, puis cliquez sur **Connecter Google Drive** et validez le code affiché sur `https://www.google.com/device`.

## Afficher sur Apple TV

- **VLC ou Owlfiles (WebDAV)** : ajoutez un serveur WebDAV avec `http://<IP_DU_PI>:8090/webdav/`.
- **VLC (Flux réseau M3U)** : ouvrez `http://<IP_DU_PI>:8090/playlist.m3u`.
- **Mode Diaporama TV (`/tv`)** : ouvrez `http://<IP_DU_PI>:8090/tv` (ex. via AirPlay depuis iPhone, iPad ou Mac).
