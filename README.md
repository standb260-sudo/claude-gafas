# ClaudeGafas

App de iPhone para hablar con Claude a través de las Ray-Ban Meta (Gen 2).
Fase 1: solo voz. Las gafas funcionan como audífonos Bluetooth (micrófono y altavoces).

**Cómo funciona:** tocas Hablar → hablas por las gafas → el iPhone pasa tu voz a texto → se la manda a Claude → la respuesta se lee en voz alta por las gafas.

## Cómo se compila (sin Xcode)

GitHub Actions compila la app en una Mac en la nube (`build.sh`) cada vez que cambia el código, y la sube a **TestFlight**. Desde TestFlight la instalas en el iPhone.

Secretos necesarios en GitHub (Settings → Secrets and variables → Actions):

| Secreto | Qué es |
|---|---|
| `TEAM_ID` | Tu Team ID de Apple Developer (10 caracteres) |
| `ASC_KEY_ID` | Key ID de la clave de API de App Store Connect |
| `ASC_ISSUER_ID` | Issuer ID de esa clave |
| `ASC_KEY_P8` | Contenido completo del archivo `AuthKey_XXXX.p8` |

Sin esos secretos, el workflow solo comprueba que el código compila.

## Usarla

- Empareja las gafas con la app Meta AI y deja el Bluetooth encendido.
- Abre la app, toca la rueda ⚙️ y pega tu API key de Claude (de console.anthropic.com).
- Toca **Hablar**, haz tu pregunta y quédate en silencio: se envía sola.
- Sin tocar la pantalla: Ajustes → Botón de Acción → Atajo → **Preguntar a Claude**, o di "Oye Siri, preguntar a Claude Gafas".

## Notas

- La API key se guarda solo en el llavero del iPhone, no en el código.
- Por defecto usa Claude Haiku (rápido). Puedes cambiar a Sonnet en Ajustes.
- Fase 2 (pendiente): usar la cámara de las gafas con el kit oficial de Meta.
