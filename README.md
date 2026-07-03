# meetrec

Grabador de audio de aplicaciones para macOS, pensado para **grabar reuniones**
(Google Meet en Firefox, o cualquier app) y **transcribirlas después localmente**.
Corre en la terminal, usa solo APIs nativas de Apple y nada sale de tu Mac.

```
$ meetrec

 ✻ meetrec — grabador local de reuniones y audio de apps

 ¿Qué querés grabar?

 ❯ [ ] Todo el audio del sistema
   [x] Firefox  org.mozilla.firefox  · audio
   [ ] Music  com.apple.Music

 ↑/↓ mover · espacio marcar · enter grabar · r refrescar · q salir

 ¿Incluir tu micrófono?

 ❯ Con micrófono — tu voz también queda grabada (recomendado para reuniones)
   Sin micrófono — solo el audio de la app

 ● grabando  Firefox
   2026-07-03_14-30-05_Firefox.wav · 48.0 kHz · estéreo · 24-bit

   APP ████████████░░░░░░░░░░░░░░░░  -14.2 dB  pico  -3.1 dB
   MIC ████░░░░░░░░░░░░░░░░░░░░░░░░  -32.0 dB  pico -18.4 dB

   00:42:10 · 726.0 MB   espacio pausa · q terminar
```

Al terminar una grabación no se cierra la app: volvés al menú para grabar
otra (o `q` para salir).

## Requisitos

- macOS 14.4 o posterior (usa los *process taps* de Core Audio; probado en macOS 26)
- Xcode Command Line Tools (`xcode-select --install`) para compilar

## Compilar e instalar

```sh
cd meeting-recorder-app
swift build -c release
# opcional: dejarlo disponible como comando
sudo cp .build/release/meetrec /usr/local/bin/
```

## Permisos (solo la primera vez)

Al iniciar la primera grabación, macOS pide dos permisos **para tu terminal**
(Terminal.app, iTerm, etc.):

1. **Grabación del audio del sistema** — aparece un diálogo; aceptalo.
   Si lo negaste por error: Ajustes del Sistema → Privacidad y seguridad →
   Grabación de pantalla y audio del sistema → sección «Solo grabación del
   audio del sistema» → habilitá tu terminal.
2. **Micrófono** (solo si grabás con micrófono) — Ajustes del Sistema →
   Privacidad y seguridad → Micrófono.

No hace falta el permiso de grabación de *pantalla*: la app usa la API moderna
de taps de audio, que tiene su propio permiso más acotado.

## Uso

```sh
meetrec                      # interactivo: elegís app y micrófono con las flechas
meetrec --list               # ver qué procesos tienen audio ahora
meetrec --app Firefox        # directo, sin menú de apps
meetrec --system             # todo el audio del sistema
meetrec --app Firefox --no-mic --out ~/Reuniones
meetrec --app Firefox --seconds 7200   # corte automático a las 2 h
```

En los menús: **↑/↓** mueven, **espacio** marca (podés elegir varias apps),
**enter** confirma, **r** refresca la lista, **esc** vuelve atrás.

| Opción | Descripción |
|---|---|
| `--mic` / `--no-mic` | incluir o no tu micrófono en la mezcla (si no, se pregunta) |
| `--mic-gain <f>` | ganancia del micrófono en la mezcla (default `1.0`) |
| `--out <carpeta>` | destino (default `~/Documents/Grabaciones`) |
| `--seconds <n>` | detener automáticamente a los *n* segundos |
| `--sha256` | imprimir hash de integridad del archivo al terminar |
| `--all` | con `--list`, mostrar también procesos del sistema |

Durante la grabación: **espacio** pausa/reanuda, **q** termina y cierra el
archivo limpiamente (volvés al menú); **Ctrl-C** también guarda y cierra,
pero sale de la app.

### Notas de uso

- **El audio es por aplicación, no por ventana**: en macOS el audio pertenece a
  procesos. Para un Meet en Firefox, elegí «Firefox»: todo el audio de la
  reunión sale por ese proceso.
- **Grabá con micrófono para reuniones**: el audio de la app trae la voz de los
  demás; tu propia voz solo entra por el micrófono. Sin mic, tu lado de la
  conversación no queda grabado.
- Si tu app **no aparece en la lista**, es porque todavía no reprodujo audio
  desde que se abrió. Entrá a la reunión (o reproducí cualquier cosa) y tocá
  `r` para refrescar.
- Podés **cambiar de salida de audio** (auriculares, AirPods) a mitad de
  reunión: la captura se reconecta sola en menos de un segundo.
- La grabación con pausa no deja silencio: el tramo pausado directamente no
  existe en el archivo.

## Calidad y formato

- WAV PCM **24-bit estéreo sin pérdida**, a la frecuencia nativa del sistema
  (48 kHz normalmente) — ideal como fuente para transcripción local.
- ~1 GB por hora. Si una grabación supera ~3.5 h, el archivo se parte solo
  (`…parte2.wav`) para respetar el límite de 4 GB del formato WAV.
- El archivo se escribe de forma incremental: el header se actualiza cada
  segundo y se hace `fsync` cada 10 s. Si la Mac se apaga de golpe a la hora
  59, perdés como mucho unos segundos, no la reunión.
- Mientras grabás, la Mac no se duerme (assertion de energía); la pantalla
  puede apagarse igual.

## Seguridad

- **Cero red**: no hay una sola llamada de red en el código. Todo queda en tu Mac.
- **Cero dependencias externas**: solo frameworks de Apple. El código completo
  son ~1400 líneas auditables.
- El *tap* de audio y el dispositivo agregado se crean **privados**: ninguna
  otra app puede verlos ni leer de ellos.
- Archivos con permisos `0600` y carpeta `0700`: solo tu usuario puede leerlos.
- Los permisos del sistema (TCC) son revocables cuando quieras en Ajustes.
- **Ojo con iCloud**: si tenés activada la sincronización de «Escritorio y
  Documentos», la carpeta por defecto (`~/Documents/Grabaciones`) se sube a
  iCloud como cualquier otra cosa en Documentos. Si querés que las grabaciones
  no salgan de la Mac ni siquiera hacia tu propio iCloud, usá
  `--out ~/Grabaciones` (fuera de Documents) o desactivá esa sincronización.
- Para cifrado en reposo, activá FileVault (Ajustes → Privacidad y seguridad).
- `--sha256` imprime un hash de integridad por si necesitás probar que el
  archivo no fue alterado.

## Transcripción local

Cualquier herramienta local entiende estos WAV. Por ejemplo con
[whisper.cpp](https://github.com/ggml-org/whisper.cpp):

```sh
brew install whisper-cpp
# descargá un modelo una sola vez (large-v3-turbo es rápido y muy bueno en español)
whisper-cli -l es -m ggml-large-v3-turbo.bin \
  -f ~/Documents/Grabaciones/2026-07-03_14-30-05_Firefox.wav \
  --output-txt --output-srt
```

También funcionan MacWhisper, Aiko, o `mlx_whisper` si preferís algo con
interfaz o acelerado por la GPU de Apple Silicon.

## Cómo funciona

```
tap privado del proceso (Firefox…) ──┐
                                     ├─ aggregate device privado ─ IOProc
micrófono (opcional, con drift comp) ┘            │
                                        cola en memoria (tope 60 s)
                                                  │
                                        hilo escritor → WAV 24-bit
                                        (header cada 1 s · fsync cada 10 s)
```

Usa `CATapDescription` + `AudioHardwareCreateProcessTap` (macOS 14.4+) — la
misma API con la que Apple reemplazó a las viejas extensiones de audio
virtuales — dentro de un *aggregate device* privado cuyo reloj maestro es tu
dispositivo de salida, con compensación de deriva en tap y micrófono para que
una reunión de 2 horas no acumule desfase.
