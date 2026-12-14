import { useCallback, useLayoutEffect, useRef } from 'react'

/**
 * Slide list rows to their new places when the order changes (the FLIP trick).
 *
 * After each reorder, every registered row is measured, and any that moved is
 * started back where it was and animated home. Positions are kept in page
 * coordinates so scrolling between updates isn't mistaken for a reorder. New
 * rows just appear; there is no previous position to come from.
 *
 * `order` should change exactly when the rows do (their ids joined, say), so a
 * progress tick re-rendering the page doesn't measure everything for nothing.
 */
export function useFlip(order: string) {
  const nodes = useRef(new Map<string, HTMLElement>())
  const tops = useRef(new Map<string, number>())
  // One stable callback per key. A fresh one every render would have React
  // detach and reattach every row on each pass.
  const callbacks = useRef(new Map<string, (node: HTMLElement | null) => void>())

  // biome-ignore lint/correctness/useExhaustiveDependencies: `order` is the trigger, by design
  useLayoutEffect(() => {
    const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches
    const seen = new Set<string>()
    for (const [key, node] of nodes.current) {
      seen.add(key)
      // A row caught mid-slide would be measured partway; settle it first.
      for (const animation of node.getAnimations()) animation.cancel()
      const top = node.getBoundingClientRect().top + window.scrollY
      const previous = tops.current.get(key)
      tops.current.set(key, top)
      if (previous === undefined || reduceMotion) continue
      const delta = previous - top
      if (Math.abs(delta) < 1) continue
      node.animate([{ transform: `translateY(${delta}px)` }, { transform: 'translateY(0)' }], {
        duration: 350,
        easing: 'cubic-bezier(0.2, 0.8, 0.2, 1)',
      })
    }
    for (const key of tops.current.keys()) if (!seen.has(key)) tops.current.delete(key)
  }, [order])

  return useCallback((key: string) => {
    let callback = callbacks.current.get(key)
    if (!callback) {
      callback = (node: HTMLElement | null) => {
        if (node) nodes.current.set(key, node)
        else {
          nodes.current.delete(key)
          callbacks.current.delete(key)
        }
      }
      callbacks.current.set(key, callback)
    }
    return callback
  }, [])
}
