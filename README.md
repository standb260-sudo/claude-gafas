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
- Manos libres: di «Claude, …» y tu pregunta (también con la pantalla apagada). Conversación continua opcional.
- Cámara (Fase 2): con el kit oficial de Meta (Wearables Device Access Toolkit 1.2.0). Cuando la pregunta lo necesita («¿qué es esto?», «léeme este cartel») la app toma una foto con las gafas y se la manda a Claude. Requiere el Modo desarrollador en la app Meta AI y conectar la app en Ajustes → Cámara de las gafas.

## Créditos

El botón de las gafas (1 toque = hablar, 2 toques = con foto), las fotos nítidas con `capturePhoto` y los sonidos
se inspiran en [VisionClaude — edición para lentes](https://github.com/marqdomi/visionclaude-glasses)
(licencia MIT), de @marqdomi, @nathanbolda y @mrdulasolutions.
