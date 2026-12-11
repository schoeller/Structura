# Structura app source for AltStore / SideStore

Add this address as a source:

    https://raw.githubusercontent.com/schoeller/Structura/altstore-source/apps.json

It lists the current iPhone release of Structura. The listed file is the
UNSIGNED app build from GitHub CI. AltStore or SideStore signs it with your own
Apple account when installing, and renews the signature afterwards. A free
Apple account works; its signatures last seven days.

Releases up to and including v0.15.1 produced iPhone files that could not be
signed and are therefore not listed.
