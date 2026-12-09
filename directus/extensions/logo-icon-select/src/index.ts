import { defineInterface } from '@directus/extensions-sdk';
import InterfaceComponent from './interface.vue';

export default defineInterface({
	id: 'logo-icon-select',
	name: 'Logo Icon Select',
	icon: 'pets',
	description: 'Pick an animal or species icon for the logo.',
	component: InterfaceComponent,
	options: null,
	types: ['string'],
	group: 'selection',
});
