import { SITE_DEFAULTS } from './site-defaults'

/**
 * "01816-917164" → "+8801816917164". Accepts local (01…), 8801… or +8801… forms.
 * An empty value (e.g. a field left blank in the admin, or an empty database) falls back to the
 * hotline from the brief, so a missing number never breaks a page.
 */
export function toE164BD(phone: string | null | undefined): string {
  const digits = (phone || SITE_DEFAULTS.hotline).replace(/\D/g, '')
  if (digits.startsWith('880')) return `+${digits}`
  if (digits.startsWith('0')) return `+88${digits}`
  return `+${digits}`
}

export const telHref = (phone: string | null | undefined) => `tel:${toE164BD(phone)}`

export function whatsappHref(phone: string | null | undefined, message?: string) {
  const number = toE164BD(phone || SITE_DEFAULTS.whatsapp).replace('+', '')
  return `https://wa.me/${number}${message ? `?text=${encodeURIComponent(message)}` : ''}`
}
