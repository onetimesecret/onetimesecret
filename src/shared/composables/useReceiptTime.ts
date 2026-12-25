// src/shared/composables/useReceiptTime.ts

import { useDurationFormat, type DurationUnit } from '@/shared/composables/useDurationFormat';
import { computed, unref } from 'vue';
import { useI18n } from 'vue-i18n';

// Use elapsed time, even when a short-lived link crosses midnight.
function scale(seconds: number): [DurationUnit, number] {
  if (seconds >= 86400) return ['day', 86400];
  if (seconds >= 3600) return ['hour', 3600];
  if (seconds >= 60) return ['minute', 60];
  return ['second', 1];
}

export function useReceiptTime() {
  const { t, locale } = useI18n();
  const { formatDuration, formatDurationPart } = useDurationFormat();
  const tag = computed(() => (unref(locale) || 'en').replaceAll('_', '-'));
  const relative = computed(() => new Intl.RelativeTimeFormat([tag.value, 'en']));
  const justNow = computed(() =>
    new Intl.RelativeTimeFormat([tag.value, 'en'], { numeric: 'auto' }).format(0, 'second')
  );

  // Keep the list compact and never show zero minutes for a live link.
  function formatTTL(seconds: number): string {
    const [unit, size] = scale(seconds);
    return formatDurationPart(Math.floor(seconds / size), unit);
  }

  // The receipt list API returns the original lifetime, not a countdown.
  function formatLifespan(seconds: number): string {
    return `${t('web.LABELS.lifespan')}: ${formatDuration(seconds)}`;
  }

  // Match the timeline's nearest unit in both Help and the relative time.
  function roundedDistance(seconds: number): [number, DurationUnit] {
    const [unit, size] = scale(Math.abs(seconds));
    const count = Math.max(1, Math.round(Math.abs(seconds) / size));
    return [Math.sign(seconds) * count, unit];
  }

  function formatRemainingDuration(seconds: number): string {
    return formatDurationPart(...roundedDistance(seconds));
  }

  function formatRelativeTime(date: Date, now = new Date()): string {
    const seconds = (date.getTime() - now.getTime()) / 1000;
    if (seconds <= 0 && seconds > -60) return justNow.value;
    return relative.value.format(...roundedDistance(seconds));
  }

  return { formatTTL, formatLifespan, formatRelativeTime, formatRemainingDuration };
}
