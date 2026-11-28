/*
 * Declarations for the part of the CPython 2.7 C API that this plug-in uses.
 *
 * The macOS SDK has no Python 2.7 headers or library. The plug-in links libpython2.7.tbd,
 * which is in this directory, as a weak library with a run-path install name. Each symbol
 * declared here is therefore NULL at run time when no directory in the run-path list of
 * the plug-in has a usable Python.framework/Versions/2.7.
 *
 * A symbol that is added here must also be added to libpython2.7.tbd.
 */

#ifndef Py_PYTHON_H
#define Py_PYTHON_H

#include <stdio.h>
#include <sys/types.h>

#define PY_MAJOR_VERSION 2
#define PY_MINOR_VERSION 7
#define PY_MICRO_VERSION 18
#define PY_VERSION_HEX 0x020712F0
#define PYTHON_API_VERSION 1013

#define PyAPI_FUNC(RTYPE) extern RTYPE __attribute__((weak_import))
#define PyAPI_DATA(RTYPE) extern RTYPE __attribute__((weak_import))

typedef ssize_t Py_ssize_t;

typedef struct _typeobject PyTypeObject;

typedef struct _object {
	Py_ssize_t ob_refcnt;
	PyTypeObject *ob_type;
} PyObject;

/* Written as in CPython, because pyobjc-compat.h defines the same two macros again. */
#define Py_REFCNT(ob) (((PyObject*)(ob))->ob_refcnt)
#define Py_TYPE(ob) (((PyObject*)(ob))->ob_type)

/* The macro forms in CPython need the layout of PyTypeObject. These functions accept NULL. */
PyAPI_FUNC(void) Py_IncRef(PyObject *);
PyAPI_FUNC(void) Py_DecRef(PyObject *);

#define Py_INCREF(op) Py_IncRef((PyObject *)(op))
#define Py_DECREF(op) Py_DecRef((PyObject *)(op))
#define Py_XINCREF(op) Py_IncRef((PyObject *)(op))
#define Py_XDECREF(op) Py_DecRef((PyObject *)(op))

PyAPI_DATA(PyObject) _Py_NoneStruct;
#define Py_None (&_Py_NoneStruct)

PyAPI_DATA(PyObject *) PyExc_RuntimeError;
PyAPI_DATA(PyObject *) PyExc_SyntaxError;

PyAPI_DATA(PyTypeObject) PyTuple_Type;
PyAPI_FUNC(int) PyType_IsSubtype(PyTypeObject *, PyTypeObject *);

#define PyObject_TypeCheck(ob, tp) (Py_TYPE(ob) == (tp) || PyType_IsSubtype(Py_TYPE(ob), (tp)))
#define PyTuple_Check(op) PyObject_TypeCheck(op, &PyTuple_Type)

typedef int (*initproc)(PyObject *, PyObject *, PyObject *);

PyAPI_FUNC(void) Py_Initialize(void);

typedef enum { PyGILState_LOCKED, PyGILState_UNLOCKED } PyGILState_STATE;
PyAPI_FUNC(PyGILState_STATE) PyGILState_Ensure(void);
PyAPI_FUNC(void) PyGILState_Release(PyGILState_STATE);

PyAPI_FUNC(PyObject *) PyImport_Import(PyObject *name);
PyAPI_FUNC(PyObject *) PyImport_ImportModule(const char *name);
PyAPI_FUNC(PyObject *) PyModule_GetDict(PyObject *);
PyAPI_FUNC(PyObject *) PyDict_GetItemString(PyObject *dp, const char *key);

PyAPI_FUNC(PyObject *) PyObject_GetAttrString(PyObject *, const char *);
PyAPI_FUNC(PyObject *) PyObject_Str(PyObject *);
PyAPI_FUNC(PyObject *) PyObject_CallObject(PyObject *callable_object, PyObject *args);
PyAPI_FUNC(PyObject *) PyObject_CallMethod(PyObject *o, char *method, char *format, ...);
PyAPI_FUNC(int) PyCallable_Check(PyObject *o);

PyAPI_FUNC(PyObject *) PyTuple_New(Py_ssize_t size);
PyAPI_FUNC(Py_ssize_t) PyTuple_Size(PyObject *);
PyAPI_FUNC(PyObject *) PyTuple_GetItem(PyObject *, Py_ssize_t);
PyAPI_FUNC(int) PyTuple_SetItem(PyObject *, Py_ssize_t, PyObject *);

PyAPI_FUNC(PyObject *) PyString_FromString(const char *);
PyAPI_FUNC(char *) PyString_AsString(PyObject *);
PyAPI_FUNC(long) PyInt_AsLong(PyObject *);
PyAPI_FUNC(int) PyArg_Parse(PyObject *, const char *, ...);

PyAPI_FUNC(PyObject *) PyErr_Occurred(void);
PyAPI_FUNC(void) PyErr_Clear(void);
PyAPI_FUNC(void) PyErr_Print(void);
PyAPI_FUNC(void) PyErr_Fetch(PyObject **, PyObject **, PyObject **);
PyAPI_FUNC(void) PyErr_Restore(PyObject *, PyObject *, PyObject *);
PyAPI_FUNC(void) PyErr_NormalizeException(PyObject **, PyObject **, PyObject **);
PyAPI_FUNC(int) PyErr_GivenExceptionMatches(PyObject *, PyObject *);
PyAPI_FUNC(void) PyErr_SetString(PyObject *, const char *);

typedef void (*PyCapsule_Destructor)(PyObject *);
PyAPI_FUNC(PyObject *) PyCapsule_New(void *pointer, const char *name, PyCapsule_Destructor destructor);
PyAPI_FUNC(void *) PyCapsule_GetPointer(PyObject *capsule, const char *name);
PyAPI_FUNC(void *) PyCObject_AsVoidPtr(PyObject *);

#endif
