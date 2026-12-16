Module {
	name: 'embedded'
	description: 'Explicit-lifetime V embedded systems and HAL/RTOS interoperability library: target board inventory, static/fixed-pool memory policies, capability-checked HAL, calibrated sensor drivers, ISR-safe RTOS primitives, monotonic watchdog health monitoring, and NOR flash geometry/wear/partition simulation'
	version: '0.3.0'
	license: 'MIT'
	author: 'Lukasz Radkiewicz'
	repo_url: 'https://github.com/radoxv/embedded'
	repo_branch: 'main'
	dependencies: [
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
		'https://github.com/radoxv/storage',
	]
}
