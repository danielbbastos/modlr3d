// Created on: 1997-02-21
// Created by: Laurent BOURESCHE
// Copyright (c) 1997-1999 Matra Datavision
// Copyright (c) 1999-2014 OPEN CASCADE SAS
//
// This file is part of Open CASCADE Technology software library.
//
// This library is free software; you can redistribute it and/or modify it under
// the terms of the GNU Lesser General Public License version 2.1 as published
// by the Free Software Foundation, with special exception defined in the file
// OCCT_LGPL_EXCEPTION.txt. Consult the file LICENSE_LGPL_21.txt included in OCCT
// distribution for complete text of the license and disclaimer of any warranty.
//
// Alternatively, this file may be used under the terms of Open CASCADE
// commercial license or contractual agreement.

#ifndef _BRepBlend_SurfCurvConstRadInv_HeaderFile
#define _BRepBlend_SurfCurvConstRadInv_HeaderFile

#include <Adaptor3d_Surface.hxx>
#include <Blend_SurfCurvFuncInv.hxx>
#include <gp_Ax1.hxx>
#include <math_Vector.hxx>

class math_Matrix;

//! Function of reframing between a restriction surface of the
//! surface and a curve.
//! Class used to compute a solution of the
//! surfRstConstRad problem on a done restriction of the
//! surface.
//! The vector <X> used in Value, Values and Derivatives
//! methods has to be the vector of the parametric
//! coordinates wguide, wcurv, wrst where wguide is the
//! parameter on the guide line, wcurv is the parameter on
//! the curve, wrst is the parameter on the restriction on
//! the surface.
class BRepBlend_SurfCurvConstRadInv : public Blend_SurfCurvFuncInv
{
public:
  DEFINE_STANDARD_ALLOC

  Standard_EXPORT BRepBlend_SurfCurvConstRadInv(const occ::handle<Adaptor3d_Surface>& S,
                                                const occ::handle<Adaptor3d_Curve>&   C,
                                                const occ::handle<Adaptor3d_Curve>&   Cg);

  Standard_EXPORT void Set(const double R, const int Choix);

  //! returns 3.
  Standard_EXPORT int NbEquations() const override;

  //! computes the values <F> of the Functions for the
  //! variable <X>.
  //! Returns True if the computation was done successfully,
  //! False otherwise.
  Standard_EXPORT bool Value(const math_Vector& X, math_Vector& F) override;

  //! returns the values <D> of the derivatives for the
  //! variable <X>.
  //! Returns True if the computation was done successfully,
  //! False otherwise.
  Standard_EXPORT bool Derivatives(const math_Vector& X, math_Matrix& D) override;

  //! returns the values <F> of the functions and the derivatives
  //! <D> for the variable <X>.
  //! Returns True if the computation was done successfully,
  //! False otherwise.
  Standard_EXPORT bool Values(const math_Vector& X, math_Vector& F, math_Matrix& D) override;

  //! Set the restriction on which a solution has to be found.
  Standard_EXPORT void Set(const occ::handle<Adaptor2d_Curve2d>& Rst) override;

  //! Returns in the vector Tolerance the parametric tolerance
  //! for each of the 3 variables;
  //! Tol is the tolerance used in 3d space.
  Standard_EXPORT void GetTolerance(math_Vector& Tolerance, const double Tol) const override;

  //! Returns in the vector InfBound the lowest values allowed
  //! for each of the 3 variables.
  //! Returns in the vector SupBound the greatest values allowed
  //! for each of the 3 variables.
  Standard_EXPORT void GetBounds(math_Vector& InfBound, math_Vector& SupBound) const override;

  //! Returns true if Sol is a zero of the function.
  //! Tol is the tolerance used in 3d space.
  Standard_EXPORT bool IsSolution(const math_Vector& Sol, const double Tol) override;

  //! With True, the solution is the rolling ball of BRepBlend_SurfRstConstRad
  //! (the mid-point of the contact points in the guide's normal plane, the
  //! centre at the radius along the surface's unit normal and from the curve,
  //! square to the curve's tangent there); with False (the default) both
  //! contact points lie in the guide's normal plane.
  Standard_EXPORT void SetRollingBall(const bool OnOff);

  //! The surface is one of revolution round Axis and the curve a circle on that
  //! axis: with the rolling ball, the curve's contact lies in the plane through
  //! the axis and the surface's contact (see BRepBlend_SurfRstConstRad::SetAxis).
  Standard_EXPORT void SetAxis(const gp_Ax1& Axis);

  //! With the rolling ball: holds the contact on the curve at its parameter W
  //! (the ball pivots on that point), until Unpin.
  Standard_EXPORT bool Pin(const double W) override;

  Standard_EXPORT void Unpin() override;

private:
  //! The rolling ball's equations.
  bool RollingValues(const math_Vector& X, math_Vector& F, math_Matrix* D) const;

  occ::handle<Adaptor3d_Surface> surf;
  occ::handle<Adaptor3d_Curve>   curv;
  occ::handle<Adaptor3d_Curve>   guide;
  occ::handle<Adaptor2d_Curve2d> rst;
  double                         ray;
  int                            choix;
  bool                           rolling;
  bool                           hasaxis;
  gp_Ax1                         axis;
  bool                           pinned;
  double                         pinW;
};

#endif // _BRepBlend_SurfCurvConstRadInv_HeaderFile
