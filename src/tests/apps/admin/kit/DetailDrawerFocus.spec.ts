// src/tests/apps/admin/kit/DetailDrawerFocus.spec.ts

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h, nextTick, ref } from 'vue';

/**
 * Where the focus goes when a confirm dialog over a drawer closes, with the
 * REAL headlessui: the stubs other admin specs use have no focus handling.
 *
 * A drawer under an open dialog is inert. When the dialog is gone, headlessui
 * gives the drawer its initial focus again, which is its first control.
 */

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span />', props: ['collection', 'name', 'class', 'size'] },
}));

// headlessui's Dialog watches its panel with a ResizeObserver; jsdom has none.
vi.stubGlobal(
  'ResizeObserver',
  class {
    observe(): void {}
    unobserve(): void {}
    disconnect(): void {}
  }
);

import AdminConfirmDialog from '@/apps/admin/components/kit/AdminConfirmDialog.vue';
import DetailDrawer from '@/apps/admin/components/kit/DetailDrawer.vue';
import { __resetElevationPromptHosts } from '@/apps/admin/composables/useElevationPromptHost';
import { createTestI18n } from '@tests/setup';

const byTestId = (id: string) => document.querySelector<HTMLElement>(`[data-testid="${id}"]`);
const closeButton = () =>
  byTestId('drawer')!.querySelector<HTMLElement>('[aria-label="web.LABELS.close"]')!;

/** Let headlessui's transitions, focus microtasks and portals settle. */
async function settle(): Promise<void> {
  for (let i = 0; i < 5; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 10));
    await flushPromises();
  }
}

describe('DetailDrawer focus after a dialog over it closes (real headlessui)', () => {
  let wrapper: VueWrapper | undefined;

  afterEach(() => {
    wrapper?.unmount();
    wrapper = undefined;
    __resetElevationPromptHosts();
    document.body.replaceChildren();
  });

  /** A drawer with two actions that each open the confirm dialog. */
  async function openDrawer() {
    const drawer = ref(true);
    const confirm = ref(false);
    const showSecond = ref(true);
    const action = (id: string) =>
      h(
        'button',
        {
          type: 'button',
          'data-testid': id,
          // As the override form does: its button is disabled under its dialog.
          disabled: confirm.value,
          onClick: () => (confirm.value = true),
        },
        [h('span', { 'data-testid': `${id}-label` }, id)]
      );
    const Harness = defineComponent({
      setup: () => () =>
        h(
          DetailDrawer,
          {
            open: drawer.value,
            title: 'alice@example.com',
            testid: 'drawer',
            'onUpdate:open': (value: boolean) => (drawer.value = value),
          },
          {
            default: () => [
              action('first'),
              showSecond.value ? action('second') : null,
              h(AdminConfirmDialog, {
                open: confirm.value,
                title: 'Purge',
                'onUpdate:open': (value: boolean) => (confirm.value = value),
                onConfirm: () => {
                  confirm.value = false;
                  showSecond.value = false;
                },
              }),
            ],
          }
        ),
    });
    wrapper = mount(Harness, {
      attachTo: document.body,
      global: { plugins: [createTestI18n()] },
    });
    await settle();
    return { drawer };
  }

  /** `keyboard` puts the focus on the button first; a click alone does not in every browser. */
  async function openDialogWith(id: string, how: 'keyboard' | 'click' = 'keyboard') {
    if (how === 'keyboard') byTestId(id)!.focus();
    const target = how === 'keyboard' ? byTestId(id)! : byTestId(`${id}-label`)!;
    target.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    await settle();
    expect(byTestId('admin-confirm-dialog')!.contains(document.activeElement)).toBe(true);
  }

  async function dialogGone() {
    await vi.waitFor(() => expect(byTestId('admin-confirm-dialog')).toBeNull());
    await settle();
  }

  it.each(['keyboard', 'click'] as const)(
    'goes back to the button that opened the dialog (%s)',
    async (how) => {
      await openDrawer();
      await openDialogWith('second', how);

      byTestId('admin-confirm-cancel')!.click();
      await dialogGone();

      expect(document.activeElement).toBe(byTestId('second'));
    }
  );

  it('goes back to it after Escape', async () => {
    await openDrawer();
    await openDialogWith('second');

    document.activeElement!.dispatchEvent(
      new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })
    );
    await dialogGone();

    expect(document.activeElement).toBe(byTestId('second'));
    expect(byTestId('drawer')).not.toBeNull();
  });

  it('goes back to the button of the last dialog, not of an earlier one', async () => {
    await openDrawer();
    for (const id of ['second', 'first']) {
      await openDialogWith(id);
      byTestId('admin-confirm-cancel')!.click();
      await dialogGone();
    }

    expect(document.activeElement).toBe(byTestId('first'));
  });

  it('stays in the drawer when the button is gone', async () => {
    await openDrawer();
    await openDialogWith('second');

    byTestId('admin-confirm-submit')!.click();
    await dialogGone();

    expect(byTestId('second')).toBeNull();
    expect(document.activeElement).toBe(closeButton());
  });

  it('starts at the first control when the drawer is opened again', async () => {
    const { drawer } = await openDrawer();
    expect(document.activeElement).toBe(closeButton());
    byTestId('second')!.focus();

    drawer.value = false;
    await nextTick();
    await vi.waitFor(() => expect(byTestId('drawer')).toBeNull());
    drawer.value = true;
    await settle();

    expect(document.activeElement).toBe(closeButton());
  });
});
