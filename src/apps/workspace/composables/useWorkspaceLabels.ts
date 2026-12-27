// src/apps/workspace/composables/useWorkspaceLabels.ts

import type { Organization } from '@/types/organization';
import { computed, type Ref } from 'vue';

// Compare names as they appear in the menu, where runs of whitespace collapse.
const nameKey = (name: string) => name.normalize().trim().replace(/\s+/g, ' ');

// Keep codes compact enough for the mobile trigger and out of the way of
// names that already look like a labelled workspace.
function groupCodes(group: Organization[], taken: (code: string) => boolean): string[] {
  if (group.every((org) => org.extid)) {
    for (let width = 4; width <= 6; width++) {
      const codes = group.map((org) => `[${org.extid.slice(-width)}]`);
      if (new Set(codes).size === group.length && !codes.some(taken)) return codes;
    }
  }

  // No usable short suffix. Number in a stable order without exposing internal IDs.
  const ordered = group.map((org) => org.objid).sort();
  let next = 1;
  const numbered = new Map<string, string>();
  for (const id of ordered) {
    while (taken(`[#${next}]`)) next++;
    numbered.set(id, `[#${next++}]`);
  }
  return group.map((org) => numbered.get(org.objid)!);
}

/** Label duplicate names consistently across workspace choices without renaming records. */
export function useWorkspaceLabels(organizations: Ref<Organization[]>) {
  const codes = computed(() => {
    const groups = new Map<string, Organization[]>();
    for (const org of organizations.value) {
      const key = nameKey(org.display_name);
      const group = groups.get(key) ?? [];
      group.push(org);
      groups.set(key, group);
    }

    const result = new Map<string, string>();
    for (const [name, group] of groups) {
      if (group.length < 2) continue;

      const labels = groupCodes(group, (code) => groups.has(`${code} ${name}`));
      group.forEach((org, index) => result.set(org.objid, labels[index]));
    }
    return result;
  });

  const workspaceCode = (org: Organization) => codes.value.get(org.objid);
  const workspaceLabel = (org: Organization) => {
    const code = workspaceCode(org);
    // Put the distinguishing part first so truncation preserves it.
    return code ? `${code} ${org.display_name}` : org.display_name;
  };
  return { workspaceCode, workspaceLabel };
}
