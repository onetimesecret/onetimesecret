<!-- src/shared/components/forms/BasicFormAlerts.vue -->

<script setup lang="ts">
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { computed } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();

  type ErrorItem = { id?: string; message: string };

  const props = defineProps({
    success: [String, Array],
    error: [String, Array as () => string[]],
    errors: {
      type: Array as () => (string | ErrorItem)[],
      default: () => [],
    },
  });

  const errorItems = computed(() => {
    const items = props.errors.length ? props.errors : props.error;
    if (!Array.isArray(items)) return [];
    return items.map((item): ErrorItem => (typeof item === 'string' ? { message: item } : item));
  });
</script>

<template>
  <div class="dark:bg-gray-800">
    <div
      v-if="error || errors.length > 0"
      class="mb-4 rounded-md bg-red-50 p-4 dark:bg-red-900">
      <div class="flex">
        <div class="shrink-0">
          <OIcon
            collection="mdi"
            name="fire-circle"
            class="size-5 text-red-400 dark:text-red-300"
            aria-hidden="true" />
        </div>
        <div class="ml-3 flex-1">
          <p class="text-sm font-medium text-red-800 dark:text-red-100">
            {{ t('web.COMMON.error') }}
          </p>
          <div class="mt-2 text-sm text-red-700 dark:text-red-200">
            <!-- Single error string -->
            <p v-if="error && typeof error === 'string'">
              {{ error }}
            </p>

            <!-- Array of errors -->
            <ul
              v-else-if="errorItems.length"
              class="list-disc space-y-1 pl-5">
              <li
                v-for="(item, index) in errorItems"
                :key="item.id ?? index"
                :id="item.id">
                {{ item.message }}
              </li>
            </ul>
          </div>
        </div>
      </div>
    </div>

    <div
      v-if="success"
      class="mb-4 rounded-md bg-green-50 p-4 dark:bg-green-900">
      <div class="flex">
        <div class="shrink-0">
          <OIcon
            collection="mdi"
            name="check-circle"
            class="size-5 text-green-400 dark:text-green-300"
            aria-hidden="true" />
        </div>
        <div class="ml-3 flex-1">
          <p class="text-sm font-medium text-green-800 dark:text-green-100">
            {{ t('web.STATUS.success') }}
          </p>
          <div class="mt-2 text-sm text-green-700 dark:text-green-200">
            <!-- Single success message -->
            <p v-if="typeof success === 'string'">
              {{ success }}
            </p>

            <!-- Array of success messages -->
            <ul v-else-if="Array.isArray(success)" class="list-disc space-y-1 pl-5">
              <li v-for="(msg, index) in success" :key="index">
                {{ msg }}
              </li>
            </ul>
          </div>
        </div>
      </div>
    </div>
  </div>
</template>
