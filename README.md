# DiagTool N1/N2

Outil de diagnostic de poste Windows avec interface graphique, écrit en PowerShell (WPF).

Je l'ai conçu pour mon quotidien de technicien support : regrouper en un seul endroit les vérifications et réparations que je lançais à la main sur un poste, et pouvoir les confier à un collègue N1 sans qu'il ait à connaître les commandes.

## Ce qu'il fait

- **Bilan de santé instantané** à l'ouverture : uptime, disque système, mémoire, réseau et accès Internet, domaine (canal sécurisé) ou Entra ID, antivirus et pare-feu, redémarrage en attente. Chaque indicateur passe au vert, à l'orange ou au rouge.
- **58 actions classées par catégorie** :

| Catégorie | Exemples |
| --- | --- |
| Système | Informations système, ressources CPU/RAM, disques, périphériques en erreur, logiciels installés, batterie |
| Réseau | Test de connectivité complet avec diagnostic, configuration IP, ping, traceroute, résolution DNS par serveur, test de ports TCP, Wi-Fi, proxy |
| Domaine et compte | Session et compte AD, canal sécurisé, jonction Entra ID, GPO appliquées, synchronisation de l'heure, administrateurs locaux |
| Services et journaux | Services automatiques arrêtés, erreurs critiques, écrans bleus, Windows Update, imprimantes, antivirus |
| Réparations | Cache DNS, renouvellement IP, Winsock, spouleur, fichiers temporaires, SFC, DISM, Windows Update, canal sécurisé, chkdsk |
| Outils Windows | Lancement rapide des consoles (services, événements, périphériques, Assistance rapide...) |

- **Rapport HTML complet** exportable, à joindre à un ticket.

## Choix de conception

- Les actions tournent en **arrière-plan** (runspaces) : l'interface reste réactive et une action longue peut être interrompue.
- Les actions qui modifient le poste demandent une **confirmation**, et celles qui exigent des droits administrateur sont signalées par un badge.
- Le **test de connectivité** ne se contente pas d'afficher des résultats : il en déduit un diagnostic (APIPA, passerelle injoignable, DNS en échec, HTTPS filtré...).
- Un seul fichier, **aucune dépendance** à installer.

## Prérequis

- Windows 10 / 11 ou Windows Server 2016 et plus
- Windows PowerShell 5.1 ou PowerShell 7+

## Utilisation

1. Télécharger `DiagTool.ps1` et `Lancer_DiagTool.bat` dans le même dossier.
2. Double-cliquer sur `Lancer_DiagTool.bat`.
3. Pour les actions marquées « ADMIN », lancer le `.bat` en tant qu'administrateur.

Le `.bat` lance le script sans fenêtre de console et en contournant la stratégie d'exécution pour cette seule exécution. Le script n'étant pas signé, lisez-le avant de l'exécuter, comme tout script récupéré sur Internet.

## Auteur

Rudy Colombel, technicien systèmes et réseaux — [rudyportfolio.fr](https://rudyportfolio.fr)
