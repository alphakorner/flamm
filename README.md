# Flamm · Rencontres à Strasbourg

Application de rencontre premium, pensée pour Strasbourg et l'Alsace. Le front tient dans **un seul fichier `index.html`** (HTML, CSS et JavaScript), publiable tel quel sur GitHub Pages, y compris depuis un téléphone Android.

> Fait par Brice Jacotet · Alpha Korner — via la bibliothèque AK Design éditée par Brice Jacotet.

---

## 1. Parcours utilisateur

1. **Site vitrine** (`#/home`) : présentation, fonctionnement, sécurité, tarifs, FAQ.
2. **Authentification** (`#/auth`) : « Avez-vous déjà un compte ? »
   - **Continuer avec Google** (logo officiel)
   - **Créer mon compte** (e-mail + mot de passe, CGU, majorité)
   - **J'ai déjà un compte** (connexion)
3. **Création du profil** en 7 étapes, directement après l'inscription (pas d'étape de code).
4. **Accès à l'app** : Accueil (récap du compte, raccourcis, grille de profils avec favori et like), Découvrir, Likes, Matchs, Messages, Profil.

**Taille d'affichage** : l'interface est en unités relatives. Par défaut « Compacte » (environ 74 %, comme un zoom navigateur dézoomé), réglable dans Paramètres › Préférences (Compacte, Normale, Grande). Sur iPhone, les champs ne provoquent pas de zoom automatique.

Le retour arrière (bouton Android, navigateur) revient **écran par écran**, onglets compris. Recharger la page garde l'écran courant.

## 2. Deux modes de fonctionnement

| | Mode démo (par défaut) | Mode comptes en ligne |
|---|---|---|
| Activation | rien à faire | renseigner `supabaseUrl` + `supabaseAnonKey` dans `index.html` |
| Comptes | locaux, sur l'appareil | vrais comptes par utilisateur (Supabase Auth) |
| Google | message explicatif | connexion Google réelle |
| Paiement | redirection Stripe ; déblocage impossible sans serveur | déblocage **automatique** après paiement |
| Profils à découvrir | profils fictifs illustrés, marqués « DÉMO » | idem pour l'instant (voir § 8) |

Le mode est choisi automatiquement : dès que les deux valeurs Supabase sont remplies, le bouton « Explorer la démo » disparaît et les vrais comptes sont utilisés.

## 3. Paiement et déblocage automatique

Le **1er palier (14,90 €)** utilise le lien de paiement Stripe : `https://buy.stripe.com/bJe7sM3Cr1Ho0Hn4t7bZe00`.

1. Le client connecté appuie sur **Payer 14,90 €**. L'app ouvre le lien Stripe en ajoutant `client_reference_id = <id du compte>__<référence commande>`.
2. Le client paie sur la page sécurisée Stripe. Flamm ne voit jamais la carte.
3. Stripe envoie l'événement `checkout.session.completed` au **Worker**, qui vérifie la signature, enregistre l'achat dans `purchases` et crée le droit dans `entitlements` (ici `premium`).
4. Au retour sur le site, la page **État du paiement** interroge les droits toutes les 3 secondes et affiche « Achat activé » dès la confirmation. Le Premium est alors débloqué sur le compte, sur tous les appareils.

Si quelqu'un paie sans être connecté, l'achat est enregistré avec son e-mail. Il est rattaché automatiquement à la première connexion avec la même adresse vérifiée (fonction `claim_pending_purchases`).

**Remboursement** (`charge.refunded`) ou **résiliation** (`customer.subscription.deleted`) : le droit est révoqué automatiquement.

### Réglages Stripe (tableau de bord)

- **Lien de paiement › Après le paiement** : rediriger vers `https://VOTRE-SITE/?paid=1`.
- **Développeurs › Webhooks › Ajouter un endpoint** : `https://VOTRE-WORKER.workers.dev/stripe/webhook`, avec les événements `checkout.session.completed`, `checkout.session.async_payment_succeeded`, `charge.refunded` et `customer.subscription.deleted`. Copier le secret `whsec_…` dans le Worker.
- Optionnel : renseigner l'identifiant `plink_…` du lien dans la table `products` (sinon le Worker reconnaît l'offre à son montant exact).

### Ce que débloque chaque offre

Les droits sont définis dans la table **`products`** (colonne `grants`, et `duration_days` pour une durée). C'est la seule source de vérité. Par défaut, `ref_1490` débloque `premium` sans expiration. Les offres à 39,90 € et 254,90 € n'ont encore ni contenu ni lien. Les prix ne changent pas.

## 4. Mise en ligne des comptes (Supabase), environ 15 minutes

1. Créer un projet sur supabase.com.
2. **SQL Editor** : coller et exécuter `supabase-schema.sql` (tables, sécurité RLS, quotas, matchs automatiques, droits).
3. **Authentication › Providers › Email** : désactiver **Confirm email** pour garder l'inscription sans étape de vérification (sinon un lien de confirmation est demandé avant d'accéder à l'app).
4. **Authentication › URL Configuration** : *Site URL* = l'adresse GitHub Pages ; ajouter la même adresse dans *Redirect URLs*.
5. **Authentication › Providers › Google** : activer et coller l'ID client et le secret créés dans Google Cloud Console (*Identifiants › ID client OAuth*, URI de redirection autorisée = celle indiquée par Supabase).
6. **Project Settings › API** : copier l'*URL* et la clé **anon** (publique) dans `index.html` :
   ```js
   backend: {
     supabaseUrl: "https://xxxx.supabase.co",
     supabaseAnonKey: "eyJ…",          // clé anon, publique
     workerUrl: "https://flamm-api.xxx.workers.dev",
     siteUrl: "https://alphakorner.github.io/apprencontre/"
   }
   ```
   **Ne jamais mettre la clé `service_role` dans `index.html`.**

## 5. Le serveur (Cloudflare Worker)

Fichier `worker.js`, à déployer sur Cloudflare (Workers › Créer › coller le code), ou avec `wrangler deploy` grâce à `wrangler.toml`.

Variables secrètes à créer (*Settings › Variables*, type **Secret*) :

| Nom | Valeur |
|---|---|
| `STRIPE_SECRET_KEY` | `sk_live_…` (ou `sk_test_…`) |
| `STRIPE_WEBHOOK_SECRET` | `whsec_…` |
| `SUPABASE_URL` | `https://xxxx.supabase.co` |
| `SUPABASE_SERVICE_ROLE_KEY` | clé `service_role` |
| `ALLOWED_ORIGIN` | `https://alphakorner.github.io` |
| `SITE_URL` | `https://alphakorner.github.io/apprencontre/` |

Routes : `/stripe/webhook` (déblocage), `/checkout` (futurs produits avec `price_…`), `/account/delete` (suppression RGPD), `/health`.

## 6. Publier sur GitHub Pages depuis Android

1. Ouvrir github.com dans le navigateur, puis aller dans le dépôt (`apprencontre`).
2. **Add file › Upload files** : envoyer tous les fichiers de ce dossier, à plat, à la racine.
3. **Settings › Pages** : *Source* = `Deploy from a branch`, branche `main`, dossier `/ (root)`.
4. Le site est en ligne quelques minutes plus tard à l'adresse indiquée.

`worker.js`, `wrangler.toml` et `supabase-schema.sql` ne servent pas au site. Ils peuvent rester dans le dépôt, car ils ne contiennent aucun secret.

## 6 bis. Installer l'application (PWA)

- **Android (Chrome, Edge, Samsung Internet)** : bouton « Installer » sur l'Accueil ou dans Paramètres › Préférences, ou menu ⋮ › Installer l'application.
- **iPhone (Safari)** : Partager › Sur l'écran d'accueil. Un guide s'affiche dans l'app.
- L'installation exige HTTPS : GitHub Pages convient.

## 7. Fichiers

| Fichier | Rôle |
|---|---|
| `index.html` | toute l'application (site, authentification, app, boutique) |
| `manifest.json`, `sw.js` | application installable (PWA) et mode hors ligne |
| `icon.svg`, `icon-192.png`, `icon-512.png`, `icon-maskable-*.png`, `apple-touch-icon.png` | icônes (Android, iPhone, navigateur) |
| `splash-*.png` | écrans de lancement iPhone (mode application) |
| `screenshot-*.png` | captures affichées par Android lors de l'installation |
| `worker.js`, `wrangler.toml` | serveur sécurisé : webhook Stripe, déblocage, suppression de compte |
| `supabase-schema.sql` | base de données, règles de sécurité, quotas, matchs |
| `_headers`, `robots.txt`, `.gitignore` | en-têtes de sécurité (hébergeurs compatibles), indexation, dépôt |

### Architecture interne de `index.html`

Modules dans un seul script : `Config` (marque, limites, offres, clés publiques), `Util`/`Validate`/`Safety`, `Store` (état et persistance), `DemoAdapter`, `Cloud` (Supabase Auth et droits), `Quotas`, `Payments`, composants UI, `Scene3D` (Three.js avec repli CSS), `Router` (routage hash et pile d'historique), `Views` (une vue par écran). Le découpage facilite une migration future vers Next.js : chaque vue deviendra une page et chaque module un fichier.

## 8. État réel et prochaines étapes

**Opérationnel dès la configuration** : comptes e-mail et Google, confirmation d'e-mail, mot de passe oublié, déblocage automatique après paiement, révocation au remboursement, suppression de compte côté serveur, quotas de likes vérifiés en base, matchs anti-doublon, messages réservés aux matchs, RLS sur toutes les tables.

**Encore en démonstration** :
- Les profils à découvrir, les likes, les matchs et les messages affichés dans l'app restent les données fictives locales. Le schéma SQL est prêt ; il reste à brancher ces écrans sur Supabase.
- La vérification par selfie fonctionne en liste d'attente.
- Les textes légaux sont des modèles à faire valider par un juriste.

## 9. Sécurité

- Aucune clé secrète dans le code client : seules l'URL Supabase, la clé `anon` et le lien `buy.stripe.com` sont publics par conception.
- Mots de passe jamais stockés dans le navigateur.
- Achats et droits écrits uniquement par le Worker après vérification de la signature Stripe (HMAC-SHA256, tolérance de 5 minutes, comparaison à temps constant).
- Politique de sécurité du contenu (CSP), échappement systématique contre le XSS, pas d'énumération des comptes.
- Réservé aux 18 ans et plus (contrôle à l'inscription et contrainte en base).

## 10. Développement local

```bash
python3 -m http.server 8080
# puis ouvrir http://localhost:8080
```
Console : `Flamm.reset()` réinitialise les données de démonstration.
