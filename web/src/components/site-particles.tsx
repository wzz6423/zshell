import { useEffect, useRef } from 'react'

const CAMERA_Z = 800
const FOV_RADIANS = (60 * Math.PI) / 180
const HALF_FOV_TAN = Math.tan(FOV_RADIANS / 2)
const AMBIENT_COUNT = 520
const PARTICLE_SIZE = 3.6
const SPRITE_SIZE = 32

type ParticleSeed = { x: number; y: number; z: number }

function createParticleSpriteMask(): HTMLCanvasElement | null {
  const mask = document.createElement('canvas')
  mask.width = mask.height = SPRITE_SIZE
  const ctx = mask.getContext('2d')
  if (!ctx) return null
  const radius = SPRITE_SIZE / 2
  const gradient = ctx.createRadialGradient(radius, radius, 0, radius, radius, radius)
  gradient.addColorStop(0, 'rgba(255,255,255,1)')
  gradient.addColorStop(0.5, 'rgba(255,255,255,0.5)')
  gradient.addColorStop(1, 'rgba(255,255,255,0)')
  ctx.fillStyle = gradient
  ctx.beginPath()
  ctx.arc(radius, radius, radius, 0, Math.PI * 2)
  ctx.fill()
  return mask
}

// Adapted from Zisla's website ambient particles (web/src/main.ts).
// PolyForm Noncommercial License 1.0.0: https://polyformproject.org/licenses/noncommercial/1.0.0
// Required Notice: Copyright 2026 Zisla Contributors (https://github.com/wzz6423/zisla)
export function SiteParticles() {
  const containerRef = useRef<HTMLDivElement>(null)

  useEffect(() => {
    const container = containerRef.current
    if (!container) return

    const canvas = document.createElement('canvas')
    const ctx = canvas.getContext('2d')
    const spriteMask = createParticleSpriteMask()
    const sprite = document.createElement('canvas')
    sprite.width = sprite.height = SPRITE_SIZE
    const spriteCtx = sprite.getContext('2d')
    if (!ctx || !spriteMask || !spriteCtx) {
      console.warn('Zshell particle background is unavailable.')
      return
    }

    const reducedMotionQuery = window.matchMedia('(prefers-reduced-motion: reduce)')
    container.append(canvas)

    const seeds: ParticleSeed[] = Array.from({ length: AMBIENT_COUNT }, () => ({
      x: Math.random(),
      y: Math.random(),
      z: (Math.random() - 0.5) * 240,
    }))

    let width = 0
    let height = 0
    let viewHeight = 0
    let viewWidth = 0
    let opacity = 0.5
    let additive = false
    let animationId: number | undefined
    let lastTime: number | null = null
    let elapsed = 0

    const resizeCanvas = () => {
      width = window.innerWidth
      height = window.innerHeight
      const dpr = Math.min(window.devicePixelRatio || 1, 2)
      canvas.width = Math.max(1, Math.round(width * dpr))
      canvas.height = Math.max(1, Math.round(height * dpr))
      canvas.style.width = `${width}px`
      canvas.style.height = `${height}px`
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
      viewHeight = 2 * HALF_FOV_TAN * CAMERA_Z
      viewWidth = height > 0 ? viewHeight * (width / height) : 0
    }

    const tintSprite = (color: string) => {
      spriteCtx.globalCompositeOperation = 'source-over'
      spriteCtx.clearRect(0, 0, SPRITE_SIZE, SPRITE_SIZE)
      spriteCtx.drawImage(spriteMask, 0, 0)
      spriteCtx.globalCompositeOperation = 'source-in'
      spriteCtx.fillStyle = color
      spriteCtx.fillRect(0, 0, SPRITE_SIZE, SPRITE_SIZE)
      spriteCtx.globalCompositeOperation = 'source-over'
    }

    const draw = () => {
      ctx.clearRect(0, 0, width, height)
      if (width <= 0 || height <= 0 || viewWidth <= 0 || viewHeight <= 0) return

      ctx.globalAlpha = opacity
      ctx.globalCompositeOperation = additive ? 'lighter' : 'source-over'
      const halfSize = PARTICLE_SIZE / 2

      for (let i = 0; i < AMBIENT_COUNT; i++) {
        const seed = seeds[i]
        const depthScale = (CAMERA_Z - seed.z) / CAMERA_Z
        const projectedWidth = viewWidth * depthScale
        const projectedHeight = viewHeight * depthScale
        const px = ((seed.x + elapsed * (0.004 + (i % 5) * 0.0008)) % 1 - 0.5) * (projectedWidth + 64)
          + Math.sin(elapsed * 0.45 + i) * 10
        const py = ((seed.y + elapsed * (0.012 + (i % 7) * 0.0015)) % 1 - 0.5) * (projectedHeight + 64)
        const sx = (px / projectedWidth + 0.5) * width
        const sy = (0.5 - py / projectedHeight) * height
        ctx.drawImage(sprite, sx - halfSize, sy - halfSize, PARTICLE_SIZE, PARTICLE_SIZE)
      }
      ctx.globalAlpha = 1
      ctx.globalCompositeOperation = 'source-over'
    }

    const animate = (now: number) => {
      animationId = undefined
      if (reducedMotionQuery.matches) {
        lastTime = now
      } else {
        const delta = lastTime === null ? 0 : Math.min((now - lastTime) / 1000, 0.05)
        lastTime = now
        elapsed += delta
      }
      draw()
      if (!document.hidden && !reducedMotionQuery.matches) animationId = requestAnimationFrame(animate)
    }

    const updateMotion = () => {
      if (animationId !== undefined) cancelAnimationFrame(animationId)
      animationId = undefined
      lastTime = null
      if (document.hidden) return
      draw()
      if (!reducedMotionQuery.matches) animationId = requestAnimationFrame(animate)
    }

    const updateTheme = () => {
      const styles = getComputedStyle(document.documentElement)
      const isDark = document.documentElement.classList.contains('dark')
      const color = styles.getPropertyValue('--particle-color').trim() || (isDark ? '#fafafa' : '#09090b')
      const rawOpacity = styles.getPropertyValue('--particle-opacity').trim()
      const parsedOpacity = Number(rawOpacity)
      opacity = rawOpacity !== '' && Number.isFinite(parsedOpacity) ? parsedOpacity : (isDark ? 0.5 : 0.42)
      additive = isDark
      tintSprite(color)
      if (!document.hidden) draw()
    }

    const handleResize = () => {
      resizeCanvas()
      if (!document.hidden) draw()
    }

    resizeCanvas()
    const themeObserver = new MutationObserver(updateTheme)
    themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['class'] })
    window.addEventListener('resize', handleResize)
    document.addEventListener('visibilitychange', updateMotion)
    reducedMotionQuery.addEventListener('change', updateMotion)
    updateTheme()
    updateMotion()

    return () => {
      if (animationId !== undefined) cancelAnimationFrame(animationId)
      themeObserver.disconnect()
      window.removeEventListener('resize', handleResize)
      document.removeEventListener('visibilitychange', updateMotion)
      reducedMotionQuery.removeEventListener('change', updateMotion)
      canvas.remove()
    }
  }, [])

  return <div ref={containerRef} className="site-particles" aria-hidden="true" />
}
