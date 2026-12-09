<template>
	<div class="logo-icon-select">
		<div class="icon-grid" role="listbox" aria-label="Logo icon">
			<button
				v-for="icon in logoIcons"
				:key="icon.name"
				type="button"
				class="icon-option"
				:class="{ selected: value === icon.name }"
				:disabled="disabled"
				role="option"
				:aria-selected="value === icon.name"
				:title="icon.label"
				@click="selectIcon(icon.name)"
			>
				<svg
					:viewBox="icon.viewBox"
					class="icon-preview"
					fill="currentColor"
					aria-hidden="true"
					v-html="icon.svg"
				/>
				<span>{{ icon.label }}</span>
			</button>
		</div>

		<button
			type="button"
			class="reset"
			:disabled="disabled || value === 'pest_control'"
			@click="selectIcon('pest_control')"
		>
			Use default insect
		</button>
	</div>
</template>

<script lang="ts">
import { defineComponent } from 'vue';
import { logoIcons } from './icons';

export default defineComponent({
	props: {
		value: {
			type: String,
			default: null,
		},
		disabled: {
			type: Boolean,
			default: false,
		},
	},
	emits: ['input'],
	setup(props, { emit }) {
		return {
			logoIcons,
			selectIcon,
		};

		function selectIcon(name: string): void {
			if (props.disabled) return;
			emit('input', name);
		}
	},
});
</script>

<style scoped>
.logo-icon-select {
	display: grid;
	gap: 10px;
}

.icon-grid {
	display: grid;
	grid-template-columns: repeat(auto-fill, minmax(92px, 1fr));
	gap: 8px;
}

.icon-option {
	display: flex;
	flex-direction: column;
	align-items: center;
	justify-content: center;
	gap: 6px;
	min-height: 82px;
	padding: 10px 6px;
	border: 1px solid var(--theme--border-normal, #ddd);
	border-radius: 10px;
	background: var(--theme--form--field--input--background, #fff);
	color: var(--theme--foreground-subdued, #666);
	cursor: pointer;
	font: inherit;
	transition:
		border-color 120ms ease,
		background-color 120ms ease,
		color 120ms ease;
}

.icon-option:hover:not(:disabled) {
	border-color: var(--theme--primary, #b45309);
	color: var(--theme--foreground, #222);
}

.icon-option.selected {
	border-color: var(--theme--primary, #b45309);
	background: var(--theme--primary-background, #fff3e6);
	color: var(--theme--primary, #b45309);
}

.icon-option:disabled {
	cursor: not-allowed;
	opacity: 0.55;
}

.icon-option span {
	font-size: 11px;
	line-height: 1.2;
	text-align: center;
}

.icon-preview {
	width: 24px;
	height: 24px;
}

.reset {
	justify-self: start;
	padding: 6px 10px;
	border: 1px solid var(--theme--border-normal, #ddd);
	border-radius: 8px;
	background: transparent;
	color: var(--theme--foreground-subdued, #666);
	cursor: pointer;
	font: inherit;
	font-size: 12px;
}

.reset:hover:not(:disabled) {
	border-color: var(--theme--primary, #b45309);
	color: var(--theme--primary, #b45309);
}

.reset:disabled {
	cursor: default;
	opacity: 0.5;
}
</style>
