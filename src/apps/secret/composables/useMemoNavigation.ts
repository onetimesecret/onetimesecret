import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
import { useUnsavedRouteGuard } from '@/shared/composables/useUnsavedRouteGuard';
import { computed, inject, onScopeDispose, provide, shallowReactive, type InjectionKey } from 'vue';
import { matchedRouteKey } from 'vue-router';

const editorsKey: InjectionKey<Set<() => boolean>> = Symbol('memoEditors');

/** One discard prompt even when several rows are waiting for a refresh. */
export function useMemoNavigation() {
  const editors = shallowReactive(new Set<() => boolean>());
  provide(editorsKey, editors);
  const unsaved = computed(() => [...editors].some((hasDraft) => hasDraft()));
  // Only a table mounted under RouterView can register route guards.
  if (inject(matchedRouteKey, null)?.value) useUnsavedRouteGuard(unsaved);
  useUnsavedInputGuard(unsaved);
  return { editingMemo: computed(() => editors.size > 0) };
}

export function trackUnsavedMemo(hasDraft: () => boolean) {
  const editors = inject(editorsKey, null);
  if (!editors) return;
  editors.add(hasDraft);
  onScopeDispose(() => editors.delete(hasDraft));
}
