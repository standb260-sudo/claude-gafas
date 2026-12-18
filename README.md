# ClaudeGafas

App de iPhone para hablar con Claude a través de las Ray-Ban Meta (Gen 2).
Fase 1: solo voz. Las gafas funcionan como audífonos Bluetooth (micrófono y altavoces).

**Cómo funciona:** tocas Hablar → hablas por las gafas → el iPhone pasa tu voz a texto → se la manda a Claude → la respuesta se lee en voz alta por las gafas.

## Instalar en el iPhone (desde la Mac)

1. Descarga este repositorio: botón verde **Code → Download ZIP**, y descomprímelo.
2. Cambia el nombre de la carpeta a `ClaudeGafas.swiftpm` y ábrela con doble clic (se abre en Xcode). También puedes abrir `Package.swift` con Xcode.
3. En Xcode, en la configuración de la app (Signing & Capabilities), elige tu equipo de Apple Developer.
4. Conecta el iPhone por cable, elígelo arriba como destino y pulsa ▶ (Run).
5. En el iPhone: Ajustes → Privacidad y seguridad → **Modo de desarrollador** (actívalo si te lo pide).
6. Abre la app, toca la rueda ⚙️ y pega tu API key de Claude (de console.anthropic.com).

## Usarla

- Empareja las gafas con la app Meta AI y deja el Bluetooth encendido.
- Toca **Hablar**, haz tu pregunta y quédate en silencio: se envía sola.
- Sin tocar la pantalla: Ajustes → Botón de Acción → Atajo → **Preguntar a Claude**, o di "Oye Siri, preguntar a ClaudeGafas".

## Notas

- La API key se guarda solo en el llavero del iPhone, no en el código.
- Por defecto usa Claude Haiku (rápido). Puedes cambiar a Sonnet en Ajustes.
- Fase 2 (pendiente): usar la cámara de las gafas con el kit oficial de Meta.
