// src/tests/i18n/item-count-message.spec.ts

/**
 * The item count of the recent secrets lists (web.LABELS.items_count), read
 * from the English source and rendered by a real vue-i18n instance. The specs
 * of the components that show it mock `t`, so they cannot see its plural form.
 *
 * The calls match production: a named `count` and no plural argument.
 */

import { createI18n } from 'vue-i18n';
import { describe, expect, it } from 'vitest';
import common from '../../../locales/content/en/00-common.json';

describe('web.LABELS.items_count', () => {
  const i18n = createI18n({
    legacy: false,
    locale: 'en',
    messages: {
      en: { items_count: common['web.LABELS.items_count'].text },
    },
  });

  it.each([
    [0, '0 Items'],
    [1, '1 Item'],
    [2, '2 Items'],
    [25, '25 Items'],
  ])('renders %i as "%s"', (count, expected) => {
    expect(i18n.global.t('items_count', { count })).toBe(expected);
  });
});
