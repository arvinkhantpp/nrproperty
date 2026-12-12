import type { CollectionConfig, FieldAccess, PayloadRequest } from 'payload'

import { hasRole, isAdmin, isAdminField, ROLES } from '@/access/roles'

// The very first account (made on the admin's "create first user" screen) has nobody to give it a role,
// so it becomes an admin by itself. Later accounts still need an admin to set the role.
const noUsersYet = async (req: PayloadRequest): Promise<boolean> =>
  (await req.payload.count({ collection: 'users', req, overrideAccess: true })).totalDocs === 0

const adminOrFirstUser: FieldAccess = async (args) =>
  isAdminField(args) || (await noUsersYet(args.req))

export const Users: CollectionConfig = {
  slug: 'users',
  admin: {
    useAsTitle: 'name',
    defaultColumns: ['name', 'email', 'role', 'active'],
    group: 'Settings',
  },
  auth: true,
  hooks: {
    beforeValidate: [
      async ({ data, operation, req }) => {
        if (operation === 'create' && data && (await noUsersYet(req))) data.role = 'admin'
        return data
      },
    ],
  },
  access: {
    // Admins manage everyone; other staff can read and update only themselves.
    read: ({ req }) => (hasRole(req.user, 'admin') ? true : { id: { equals: req.user?.id } }),
    create: isAdmin,
    update: ({ req }) => (hasRole(req.user, 'admin') ? true : { id: { equals: req.user?.id } }),
    delete: isAdmin,
  },
  fields: [
    { name: 'name', type: 'text', required: true },
    {
      name: 'role',
      type: 'select',
      required: true,
      defaultValue: 'editor',
      saveToJWT: true,
      access: { update: isAdminField, create: adminOrFirstUser },
      options: ROLES.map((r) => ({ label: r.charAt(0).toUpperCase() + r.slice(1), value: r })),
      admin: { description: 'Admin: everything. Editor: content. Sales: leads only.' },
    },
    { name: 'phone', type: 'text' },
    {
      name: 'active',
      type: 'checkbox',
      defaultValue: true,
      access: { update: isAdminField },
    },
    {
      name: 'receivesAutoAssign',
      label: 'Receives auto-assigned leads',
      type: 'checkbox',
      // New sales users join the round-robin straight away; untick to pause someone (e.g. on leave).
      defaultValue: true,
      access: { update: isAdminField },
      admin: { condition: (data) => data?.role === 'sales' },
    },
  ],
}
