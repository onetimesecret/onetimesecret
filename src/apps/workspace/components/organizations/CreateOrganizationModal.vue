<!-- src/apps/workspace/components/organizations/CreateOrganizationModal.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
import { navigationAttempt } from '@/router/navigationAttempts';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import OIcon from '@/shared/components/icons/OIcon.vue';
import { classifyError } from '@/schemas/errors';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { createOrganizationPayloadSchema, type CreateOrganizationPayload } from '@/types/organization';
import { Dialog, DialogPanel, DialogTitle, TransitionChild, TransitionRoot } from '@headlessui/vue';
import { nanoid } from 'nanoid';
import { computed, onBeforeUnmount, ref, watch } from 'vue';
import { useRouter } from 'vue-router';
import { z } from 'zod';

const { t } = useI18n();

withDefaults(defineProps<{
  open?: boolean;
}>(), {
  open: false,
});

const emit = defineEmits<{
  (e: 'close'): void;
  (e: 'afterLeave'): void;
  // IMPORTANT: Emit extid (not id) for URL navigation
  (e: 'created', orgExtid: string): void;
}>();

const organizationStore = useOrganizationStore();
const router = useRouter();

const formData = ref<CreateOrganizationPayload>({
  display_name: '',
  description: '',
});

const nameInput = ref<HTMLInputElement | null>(null);
const errors = ref<Record<string, string>>({});
const generalError = ref('');
const isSubmitting = ref(false);
// Keep retries local to this dialog. A new draft may intentionally reuse a name.
const creationRequests = new Map<string, string>();

let active = true;
onBeforeUnmount(() => {
  active = false;
});

const isFormValid = computed(() => formData.value.display_name.trim().length > 0);

// Disabling the submit button drops keyboard focus. Wait for the alert
// above the name to render before scrolling the field back into view.
watch(
  generalError,
  (message) => {
    if (!message) return;
    nameInput.value?.focus({ preventScroll: true });
    nameInput.value?.scrollIntoView({ block: 'end' });
  },
  { flush: 'post' }
);

const closeModal = () => {
  if (!isSubmitting.value) {
    resetForm();
    emit('close');
  }
};

const resetForm = () => {
  creationRequests.clear();
  formData.value = {
    display_name: '',
    description: '',
  };
  errors.value = {};
  generalError.value = '';
};

const createWorkspace = async () => {
  // Back can be waiting on the destination's permissions before this dialog unmounts.
  const attempt = navigationAttempt(router);
  if (attempt === null) return;
  const isCurrent = () => active && navigationAttempt(router) === attempt;
  const draft = JSON.stringify(formData.value);
  const requestId = creationRequests.get(draft) ?? nanoid();
  creationRequests.set(draft, requestId);
  const org = await organizationStore.createOrganization(
    { ...formData.value, creation_request_id: requestId },
    isCurrent
  );

  if (isCurrent()) {
    resetForm();
    emit('created', org.extid);
  } else if (active) {
    // Creation succeeded. Don't leave a submitted form available to send again.
    resetForm();
    emit('close');
  }
};

const handleSubmit = async () => {
  if (!isFormValid.value || isSubmitting.value) return;

  errors.value = {};
  generalError.value = '';
  isSubmitting.value = true;

  try {
    // Validate form data
    createOrganizationPayloadSchema.parse(formData.value);

    await createWorkspace();
  } catch (error) {
    if (error instanceof z.ZodError) {
      // Handle validation errors - ZodError uses .issues not .errors
      error.issues.forEach((issue) => {
        const field = issue.path[0] as string;
        errors.value[field] = issue.message;
      });
    } else {
      // Handle API errors - ApplicationError uses .message not .userMessage
      const classified = classifyError(error);
      generalError.value = classified.type === 'technical'
        ? t('web.organizations.creation_uncertain')
        : classified.message || t('web.organizations.create_error');
    }
  } finally {
    isSubmitting.value = false;
  }
};
</script>

<template>
  <TransitionRoot
    as="template"
    :show="open"
    @after-leave="emit('afterLeave')">
    <Dialog
      class="relative z-50"
      @close="closeModal">
      <TransitionChild
        as="template"
        enter="ease-out duration-300"
        enter-from="opacity-0"
        enter-to="opacity-100"
        leave="ease-in duration-200"
        leave-from="opacity-100"
        leave-to="opacity-0">
        <div class="fixed inset-0 bg-gray-500/75 transition-opacity dark:bg-gray-900/75"></div>
      </TransitionChild>

      <div class="fixed inset-0 z-10 w-screen overflow-y-auto">
        <div class="flex min-h-full items-end justify-center p-4 text-center sm:items-center sm:p-0">
          <TransitionChild
            as="template"
            enter="ease-out duration-300"
            enter-from="opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"
            enter-to="opacity-100 translate-y-0 sm:scale-100"
            leave="ease-in duration-200"
            leave-from="opacity-100 translate-y-0 sm:scale-100"
            leave-to="opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95">
            <DialogPanel class="relative overflow-hidden rounded-lg bg-white px-4 pb-4 pt-5 text-left shadow-xl transition-all dark:bg-gray-800 sm:my-8 sm:w-full sm:max-w-lg sm:p-6">
              <div>
                <div class="mx-auto flex size-12 items-center justify-center rounded-full bg-brand-100 dark:bg-brand-900">
                  <OIcon
                    collection="ph"
                    name="building-office"
                    class="size-6 text-brand-600 dark:text-brand-400"
                    aria-hidden="true" />
                </div>
                <div class="mt-3 text-center sm:mt-5">
                  <DialogTitle
                    as="h3"
                    class="text-base font-semibold leading-6 text-gray-900 dark:text-white">
                    {{ t('web.organizations.create_workspace') }}
                  </DialogTitle>
                  <div class="mt-2">
                    <p class="text-sm text-gray-500 dark:text-gray-400">
                      {{ t('web.organizations.create_organization_description') }}
                    </p>
                  </div>
                </div>
              </div>

              <form @submit.prevent="handleSubmit" class="mt-5 sm:mt-6">
                <BasicFormAlerts
                  v-if="generalError"
                  id="organization-create-error"
                  role="alert"
                  :error="generalError" />

                <div class="space-y-4">
                  <!-- Organization Name -->
                  <div>
                    <label
                      for="organization-name"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                      {{ t('web.organizations.organization_name') }}
                      <span class="text-red-500">*</span>
                    </label>
                    <input
                      id="organization-name"
                      ref="nameInput"
                      v-model="formData.display_name"
                      :readonly="isSubmitting"
                      :aria-describedby="generalError ? 'organization-create-error' : undefined"
                      type="text"
                      required
                      maxlength="100"
                      :placeholder="t('web.organizations.organization_name_placeholder')"
                      :class="[
                        'mt-1 block w-full scroll-mb-4 rounded-md shadow-sm sm:text-sm',
                        'focus:border-brand-500 focus:ring-brand-500',
                        'dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400',
                        errors.display_name
                          ? 'border-red-300 text-red-900 placeholder:text-red-300 focus:border-red-500 focus:ring-red-500'
                          : 'border-gray-300 dark:border-gray-600'
                      ]" />
                    <p v-if="errors.display_name" class="mt-1 text-sm text-red-600 dark:text-red-400">
                      {{ errors.display_name }}
                    </p>
                  </div>

                  <!-- Description (hidden for now) -->
                  <div v-if="false">
                    <label
                      for="organization-description"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                      {{ t('web.organizations.description') }}
                    </label>
                    <textarea
                      id="organization-description"
                      v-model="formData.description"
                      rows="3"
                      maxlength="500"
                      :placeholder="t('web.organizations.description_placeholder')"
                      :class="[
                        'mt-1 block w-full rounded-md shadow-sm sm:text-sm',
                        'focus:border-brand-500 focus:ring-brand-500',
                        'dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400',
                        errors.description
                          ? 'border-red-300 text-red-900 placeholder:text-red-300 focus:border-red-500 focus:ring-red-500'
                          : 'border-gray-300 dark:border-gray-600'
                      ]"></textarea>
                    <p v-if="errors.description" class="mt-1 text-sm text-red-600 dark:text-red-400">
                      {{ errors.description }}
                    </p>
                    <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                      {{ formData.description?.length || 0 }}/500
                    </p>
                  </div>
                </div>

                <div class="mt-5 sm:mt-6 sm:grid sm:grid-flow-row-dense sm:grid-cols-2 sm:gap-3">
                  <button
                    type="submit"
                    :disabled="!isFormValid || isSubmitting"
                    class="inline-flex w-full justify-center rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-brand-500 dark:hover:bg-brand-400 sm:col-start-2">
                    <span v-if="!isSubmitting">{{ t('web.organizations.create') }}</span>
                    <span v-else>{{ t('web.COMMON.processing') }}</span>
                  </button>
                  <button
                    type="button"
                    @click="closeModal"
                    :disabled="isSubmitting"
                    class="mt-3 inline-flex w-full justify-center rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600 sm:col-start-1 sm:mt-0">
                    {{ t('web.COMMON.word_cancel') }}
                  </button>
                </div>
              </form>
            </DialogPanel>
          </TransitionChild>
        </div>
      </div>
    </Dialog>
  </TransitionRoot>
</template>
