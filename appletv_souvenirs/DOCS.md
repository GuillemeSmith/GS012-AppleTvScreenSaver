# Apple TV Souvenirs (Google Drive Cloud)

Serveur ultra-léger (~20 Mo de RAM) réservé au Wi-Fi local pour afficher vos photos et vidéos sur votre Apple TV, stockées à **100 % sur Google Drive (0 Mo stocké sur la carte SD du Raspberry Pi)**.

## Configuration de l'add-on

- `port` *(défaut : `8090`)* : port d'écoute HTTP sur le réseau local.
- `initial_pin` *(défaut : `1234`)* : code PIN initial utilisé pour protéger l'ajout, la suppression et les réglages. Pensez à le modifier avant le premier démarrage.

## Connecter Google Drive (0 Mo sur le Raspberry Pi)

1. Créez un projet gratuit sur [Google Cloud Console](https://console.cloud.google.com/) et activez **Google Drive API**.
2. Dans **Écran de consentement OAuth**, choisissez **Externe** et ajoutez votre email dans **Utilisateurs tests**.
3. Dans **Identifiants → Créer → ID client OAuth**, sélectionnez **Application de bureau** *(c'est simplement le nom du type de clé OAuth Google permettant de synchroniser dans les deux sens — rien à installer sur PC et 0 Mo sur le Raspberry Pi)*.
4. Ouvrez l'interface Web du serveur depuis votre Wi-Fi local (`http://<IP_DU_PI>:8090`), entrez votre PIN puis ouvrez **⚙️ Réglages**.
5. Saisissez votre `Client ID`, votre `Client Secret`, et le nom (ou l'URL) du dossier Google Drive associé, puis cliquez sur **Connecter Google Drive** et validez l'autorisation Google.
6. Une fois connecté, tout ajout ou suppression effectué **soit depuis l'interface Web du serveur**, **soit directement dans le dossier Google Drive** se synchronise automatiquement sur le serveur et l'Apple TV.

## Afficher sur Apple TV

- **App native Apple TV Souvenirs** : installez `AppleTVSouvenirs.ipa` via **atvloadly** et entrez `http://<IP_DU_PI>:8090`.
- **VLC ou Owlfiles (WebDAV)** : ajoutez un serveur WebDAV avec `http://<IP_DU_PI>:8090/webdav/`.
- **VLC (Flux réseau M3U)** : ouvrez `http://<IP_DU_PI>:8090/playlist.m3u`.
- **Mode Diaporama TV (`/tv`)** : ouvrez `http://<IP_DU_PI>:8090/tv` (ex. via AirPlay depuis iPhone, iPad ou Mac).
